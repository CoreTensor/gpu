-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_e2e_fence_wait.vhd
-- Standard: VHDL-2008
-- E2E test: cmd_streamer fetches SIGNAL_FENCE + WAIT_FENCE from ring buffer,
-- routes to fence_unit, verifies fence value written and polled successfully.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gpu_e2e_fence_wait is
end entity tb_gpu_e2e_fence_wait;

architecture sim of tb_gpu_e2e_fence_wait is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Queue grant to cmd_streamer
    signal queue_valid     : std_logic := '0';
    signal queue_qid       : std_logic_vector(4 downto 0) := (others => '0');
    signal queue_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal queue_ring_size : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_rptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_wptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_accept    : std_logic;
    signal queue_release   : std_logic;
    signal queue_new_rptr  : std_logic_vector(31 downto 0);

    -- cmd_streamer DMA (reads ring buffer)
    signal cs_dma_rd_req  : dma_rd_req_t;
    signal cs_dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- cmd_streamer command output
    signal cs_cmd_valid  : std_logic;
    signal cs_cmd_header : cmd_header_t;
    signal cs_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_cmd_ready  : std_logic;

    -- fence_unit signals
    signal fu_wr_req    : dma_wr_req_t;
    signal fu_wr_data   : dma_wr_data_t;
    signal fu_wr_resp   : dma_wr_resp_t := DMA_WR_RESP_INIT;
    signal fu_rd_req    : dma_rd_req_t;
    signal fu_rd_resp   : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal fu_cmd_valid : std_logic;
    signal fu_cmd_ready : std_logic;
    signal irq_fence    : std_logic;
    signal fault_valid  : std_logic;
    signal fault_va     : std_logic_vector(63 downto 0);
    signal fault_reason : std_logic_vector(31 downto 0);

    -- Memory model (2KB)
    -- 0x000-0x027: Ring buffer (SIGNAL_FENCE 5 DWs + WAIT_FENCE 5 DWs = 40 bytes)
    -- 0x300-0x30F: Fence memory location
    type mem_t is array (0 to 2047) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));

        procedure wr32(addr : natural; val : std_logic_vector(31 downto 0)) is
        begin
            m(addr + 0) := val(7 downto 0);
            m(addr + 1) := val(15 downto 8);
            m(addr + 2) := val(23 downto 16);
            m(addr + 3) := val(31 downto 24);
        end procedure;
    begin
        -- SIGNAL_FENCE at ring offset 0 (5 DWs = 20 bytes)
        -- Header: flags=0x00 | len_dw=5 | engine=COPY | opcode=SIGNAL_FENCE
        wr32(0,  x"00" & x"05" & ENGINE_COPY & OPC_SIGNAL_FENCE);
        wr32(4,  x"00000300");  -- fence_addr_lo
        wr32(8,  x"00000000");  -- fence_addr_hi
        wr32(12, x"00000042");  -- value_lo = 0x42
        wr32(16, x"00000000");  -- value_hi

        -- WAIT_FENCE at ring offset 20 (5 DWs = 20 bytes)
        -- Header: flags=0x00 | len_dw=5 | engine=COPY | opcode=WAIT_FENCE
        wr32(20, x"00" & x"05" & ENGINE_COPY & OPC_WAIT_FENCE);
        wr32(24, x"00000300");  -- fence_addr_lo
        wr32(28, x"00000000");  -- fence_addr_hi
        wr32(32, x"00000042");  -- expected_lo = 0x42
        wr32(36, x"00000000");  -- expected_hi

        return m;
    end function;

    signal mem : mem_t := init_mem;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 200 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    -- cmd_streamer (COPY engine for fence commands)
    u_cs : entity work.cmd_streamer
        generic map (ENGINE_ID => ENGINE_COPY)
        port map (
            clk            => clk,
            rst            => rst,
            queue_valid    => queue_valid,
            queue_qid      => queue_qid,
            queue_ring_base=> queue_ring_base,
            queue_ring_size=> queue_ring_size,
            queue_rptr     => queue_rptr,
            queue_wptr     => queue_wptr,
            queue_accept   => queue_accept,
            queue_release  => queue_release,
            queue_new_rptr => queue_new_rptr,
            dma_rd_req     => cs_dma_rd_req,
            dma_rd_resp    => cs_dma_rd_resp,
            cmd_valid      => cs_cmd_valid,
            cmd_header     => cs_cmd_header,
            cmd_data       => cs_cmd_data,
            cmd_ready      => cs_cmd_ready
        );

    -- fence_unit
    u_fu : entity work.fence_unit
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => fu_cmd_valid,
            cmd_header   => cs_cmd_header,
            cmd_data     => cs_cmd_data,
            cmd_ready    => fu_cmd_ready,
            dma_wr_req   => fu_wr_req,
            dma_wr_data  => fu_wr_data,
            dma_wr_resp  => fu_wr_resp,
            dma_rd_req   => fu_rd_req,
            dma_rd_resp  => fu_rd_resp,
            irq_fence    => irq_fence,
            fault_valid  => fault_valid,
            fault_va     => fault_va,
            fault_reason => fault_reason
        );

    -- Combinational command routing: fence opcodes → fence_unit, others → consume
    fu_cmd_valid <= cs_cmd_valid when cs_cmd_header.opcode = OPC_SIGNAL_FENCE or
                                      cs_cmd_header.opcode = OPC_WAIT_FENCE
                    else '0';

    cs_cmd_ready <= fu_cmd_ready when cs_cmd_header.opcode = OPC_SIGNAL_FENCE or
                                      cs_cmd_header.opcode = OPC_WAIT_FENCE
                    else '1';

    -- DMA read responder for cmd_streamer (ring buffer)
    cs_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            cs_dma_rd_resp.ready      <= '0';
            cs_dma_rd_resp.data_valid <= '0';
            cs_dma_rd_resp.data_last  <= '0';
            if cs_dma_rd_req.valid = '1' then
                cs_dma_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(cs_dma_rd_req.addr(10 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 2048 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                cs_dma_rd_resp.data       <= beat;
                cs_dma_rd_resp.data_valid <= '1';
                cs_dma_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    -- DMA read responder for fence_unit (WAIT_FENCE polling)
    fu_rd_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            fu_rd_resp.ready      <= '0';
            fu_rd_resp.data_valid <= '0';
            fu_rd_resp.data_last  <= '0';
            if fu_rd_req.valid = '1' then
                fu_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(fu_rd_req.addr(10 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 2048 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                fu_rd_resp.data       <= beat;
                fu_rd_resp.data_valid <= '1';
                fu_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    -- Unified DMA write responder for fence_unit (SIGNAL_FENCE write)
    mem_wr : process(clk)
        variable addr_v : natural;
    begin
        if rising_edge(clk) then
            fu_wr_resp.req_ready   <= '0';
            fu_wr_resp.data_ready  <= '0';
            fu_wr_resp.bresp_valid <= '0';
            if fu_wr_req.valid = '1' and fu_wr_resp.req_ready = '0' then
                fu_wr_resp.req_ready <= '1';
            end if;
            if fu_wr_data.valid = '1' and fu_wr_resp.data_ready = '0' and
               fu_wr_resp.req_ready = '0' then
                addr_v := to_integer(unsigned(fu_wr_req.addr(10 downto 0)));
                for i in 0 to 15 loop
                    if fu_wr_data.strb(i) = '1' and (addr_v + i) < 2048 then
                        mem(addr_v + i) <= fu_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                fu_wr_resp.data_ready  <= '1';
                fu_wr_resp.bresp_valid <= '1';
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

        variable irq_seen   : boolean;
        variable fault_seen : boolean;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        report "Test: E2E SIGNAL_FENCE + WAIT_FENCE";

        -- Submit queue: SIGNAL_FENCE(20) + WAIT_FENCE(20) = 40 bytes = 0x28
        queue_valid     <= '1';
        queue_qid       <= "00000";
        queue_ring_base <= (others => '0');
        queue_ring_size <= x"00000100";  -- 256 bytes
        queue_rptr      <= x"00000000";
        queue_wptr      <= x"00000028";  -- 40 bytes
        wait until rising_edge(clk) and queue_accept = '1';
        queue_valid <= '0';

        -- Wait for release with IRQ/fault tracking
        irq_seen   := false;
        fault_seen := false;
        for i in 1 to 5000 loop
            wait until rising_edge(clk);
            if irq_fence = '1' then
                irq_seen := true;
            end if;
            if fault_valid = '1' then
                fault_seen := true;
            end if;
            if queue_release = '1' then
                exit;
            end if;
        end loop;

        check(queue_release = '1', "E2E fence_wait: queue released");
        check(queue_new_rptr = x"00000028",
              "E2E fence_wait: rptr advanced to 0x28 (40 bytes)");

        wait_cycles(2);

        -- Verify: fence value 0x42 written at 0x300
        check(mem_read64(768) = x"00000000_00000042",
              "E2E fence_wait: fence value at 0x300");

        -- Verify: IRQ was fired (from SIGNAL_FENCE)
        check(irq_seen, "E2E fence_wait: IRQ seen during execution");

        -- Verify: no fault from WAIT_FENCE
        check(not fault_seen, "E2E fence_wait: no fault from WAIT_FENCE");

        -----------------------------------------------------------------
        report "=== ALL GPU E2E FENCE WAIT TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
