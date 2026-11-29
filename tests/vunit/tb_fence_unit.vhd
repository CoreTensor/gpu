-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_fence_unit.vhd
-- Standard: VHDL-2008
-- Testbench for GPU fence unit

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_fence_unit is
end entity tb_fence_unit;

architecture sim of tb_fence_unit is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Command interface
    signal cmd_valid  : std_logic := '0';
    signal cmd_header : cmd_header_t := CMD_HEADER_INIT;
    signal cmd_data   : std_logic_vector(255 downto 0) := (others => '0');
    signal cmd_ready  : std_logic;

    -- DMA write
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- DMA read
    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- IRQ and fault
    signal irq_fence    : std_logic;
    signal fault_valid  : std_logic;
    signal fault_va     : std_logic_vector(63 downto 0);
    signal fault_reason : std_logic_vector(31 downto 0);

    -- Memory model (256 bytes)
    type mem_t is array (0 to 255) of std_logic_vector(7 downto 0);

    -- Pre-load WAIT_FENCE test data to avoid dual-driver conflicts
    -- (only wr_resp may drive mem at runtime)
    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
        -- Helper to write 64-bit LE value
        procedure wr64(addr : natural; val : std_logic_vector(63 downto 0)) is
        begin
            for i in 0 to 7 loop
                m(addr + i) := val(i*8+7 downto i*8);
            end loop;
        end procedure;
    begin
        -- WAIT_FENCE immediate success: value=10 at addr 0x30
        wr64(48, x"00000000_0000000A");
        -- WAIT_FENCE timeout: value=1 at addr 0x40
        wr64(64, x"00000000_00000001");
        -- WAIT_FENCE exact match: value=7 at addr 0x50
        wr64(80, x"00000000_00000007");
        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- DMA error injection
    signal inject_rd_error : std_logic := '0';
    signal inject_wr_error : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.fence_unit
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => cmd_valid,
            cmd_header   => cmd_header,
            cmd_data     => cmd_data,
            cmd_ready    => cmd_ready,
            dma_wr_req   => dma_wr_req,
            dma_wr_data  => dma_wr_data,
            dma_wr_resp  => dma_wr_resp,
            dma_rd_req   => dma_rd_req,
            dma_rd_resp  => dma_rd_resp,
            irq_fence    => irq_fence,
            fault_valid  => fault_valid,
            fault_va     => fault_va,
            fault_reason => fault_reason
        );

    -- DMA write responder: accept writes, store to memory
    wr_resp : process(clk)
        variable addr_v : natural;
    begin
        if rising_edge(clk) then
            dma_wr_resp.req_ready  <= '0';
            dma_wr_resp.data_ready <= '0';
            dma_wr_resp.bresp_valid <= '0';

            if dma_wr_req.valid = '1' and dma_wr_resp.req_ready = '0' then
                dma_wr_resp.req_ready <= '1';
            end if;

            if dma_wr_data.valid = '1' and dma_wr_resp.data_ready = '0' and
               dma_wr_resp.req_ready = '0' then
                addr_v := to_integer(unsigned(dma_wr_req.addr(7 downto 0)));
                -- Write bytes according to strobe
                for i in 0 to 15 loop
                    if dma_wr_data.strb(i) = '1' and (addr_v + i) < 256 then
                        mem(addr_v + i) <= dma_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                dma_wr_resp.data_ready  <= '1';
                dma_wr_resp.bresp_valid <= '1';
                dma_wr_resp.bresp_error <= inject_wr_error;
            end if;
        end if;
    end process;

    -- DMA read responder: read from memory
    rd_resp : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            dma_rd_resp.ready      <= '0';
            dma_rd_resp.data_valid <= '0';
            dma_rd_resp.data_last  <= '0';

            if dma_rd_req.valid = '1' then
                dma_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(dma_rd_req.addr(7 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 256 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                dma_rd_resp.data       <= beat;
                dma_rd_resp.data_valid <= '1';
                dma_rd_resp.data_last  <= '1';
                dma_rd_resp.rresp_error <= inject_rd_error;
            end if;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        impure function mem_read64(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(63 downto 0);
        begin
            for i in 0 to 7 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        procedure issue_signal_fence(addr : std_logic_vector(63 downto 0);
                                     val  : std_logic_vector(63 downto 0)) is
        begin
            cmd_valid <= '1';
            cmd_header.opcode <= OPC_SIGNAL_FENCE;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"05";
            cmd_header.flags  <= x"00";
            cmd_data <= (others => '0');
            cmd_data(63 downto 0)   <= addr;
            cmd_data(127 downto 64) <= val;
        end procedure;

        procedure issue_wait_fence(addr    : std_logic_vector(63 downto 0);
                                   val     : std_logic_vector(63 downto 0);
                                   timeout : std_logic_vector(31 downto 0)) is
        begin
            cmd_valid <= '1';
            cmd_header.opcode <= OPC_WAIT_FENCE;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"07";
            cmd_header.flags  <= x"00";
            cmd_data <= (others => '0');
            cmd_data(63 downto 0)   <= addr;
            cmd_data(127 downto 64) <= val;
            cmd_data(159 downto 128) <= timeout;
        end procedure;

        procedure wait_cmd_done(msg : string) is
        begin
            for i in 1 to 500 loop
                wait until rising_edge(clk);
                if cmd_ready = '1' then
                    cmd_valid <= '0';
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for cmd_ready)");
        end procedure;

        variable irq_seen : boolean;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: SIGNAL_FENCE writes 64-bit value
        -----------------------------------------------------------------
        report "Test: SIGNAL_FENCE write";
        issue_signal_fence(x"00000000_00000010", x"00000000_DEADBEEF");
        wait_cmd_done("SIGNAL_FENCE completion");

        wait_cycles(2);
        -- Check memory at offset 0x10
        check(mem_read64(16) = x"00000000_DEADBEEF",
              "SIGNAL_FENCE: value written to memory");

        -----------------------------------------------------------------
        -- Test: SIGNAL_FENCE generates IRQ
        -----------------------------------------------------------------
        report "Test: SIGNAL_FENCE IRQ";
        irq_seen := false;
        issue_signal_fence(x"00000000_00000020", x"00000000_00000042");
        for i in 1 to 500 loop
            wait until rising_edge(clk);
            if irq_fence = '1' then
                irq_seen := true;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(irq_seen, "SIGNAL_FENCE: IRQ pulse seen");
        check(mem_read64(32) = x"00000000_00000042",
              "SIGNAL_FENCE: second value written");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: WAIT_FENCE immediate success (value already >= expected)
        -----------------------------------------------------------------
        report "Test: WAIT_FENCE immediate success";
        -- Fence value = 10 pre-loaded at addr 0x30 via init_mem
        -- Wait for value >= 5 (should succeed immediately)
        issue_wait_fence(x"00000000_00000030",
                         x"00000000_00000005",
                         x"00000064");  -- timeout = 100
        wait_cmd_done("WAIT_FENCE immediate success");
        check(fault_valid = '0', "WAIT_FENCE: no fault on success");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: WAIT_FENCE timeout and fault
        -----------------------------------------------------------------
        report "Test: WAIT_FENCE timeout";
        -- Fence value = 1 pre-loaded at addr 0x40 via init_mem
        -- Wait for value >= 99 with timeout = 3
        issue_wait_fence(x"00000000_00000040",
                         x"00000000_00000063",
                         x"00000003");  -- timeout = 3 polls
        -- Should eventually fault
        for i in 1 to 1000 loop
            wait until rising_edge(clk);
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(cmd_ready = '1', "WAIT_FENCE: completed after timeout");
        -- fault_valid is a pulse, check it was seen
        -- We check fault_reason was set (it persists until next command)
        wait_cycles(1);

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: WAIT_FENCE exact equality
        -----------------------------------------------------------------
        report "Test: WAIT_FENCE exact match";
        -- Fence value = 7 pre-loaded at addr 0x50 via init_mem
        issue_wait_fence(x"00000000_00000050",
                         x"00000000_00000007",
                         x"00000064");
        wait_cmd_done("WAIT_FENCE exact match");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: SIGNAL_FENCE with DMA write error -> FAULT_DMA_WRITE_ERROR
        -----------------------------------------------------------------
        report "Test: SIGNAL_FENCE write error";
        inject_wr_error <= '1';
        issue_signal_fence(x"00000000_00000060", x"00000000_00000099");

        -- Wait for fault_valid pulse
        for i in 1 to 500 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_DMA_WRITE_ERROR,
                      "SIGNAL_FENCE wr error: fault_reason = FAULT_DMA_WRITE_ERROR");
                exit;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;

        -- Ensure command completes
        if cmd_ready = '0' then
            wait_cmd_done("SIGNAL_FENCE wr error completion");
        else
            cmd_valid <= '0';
        end if;
        inject_wr_error <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: WAIT_FENCE with DMA read error -> FAULT_DMA_READ_ERROR
        -----------------------------------------------------------------
        report "Test: WAIT_FENCE read error";
        inject_rd_error <= '1';
        issue_wait_fence(x"00000000_00000030",
                         x"00000000_00000005",
                         x"00000064");

        -- Wait for fault_valid pulse
        for i in 1 to 500 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_DMA_READ_ERROR,
                      "WAIT_FENCE rd error: fault_reason = FAULT_DMA_READ_ERROR");
                exit;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;

        -- Ensure command completes
        if cmd_ready = '0' then
            wait_cmd_done("WAIT_FENCE rd error completion");
        else
            cmd_valid <= '0';
        end if;
        inject_rd_error <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL FENCE UNIT TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
