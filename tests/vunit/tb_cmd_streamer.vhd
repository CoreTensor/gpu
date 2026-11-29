-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_cmd_streamer.vhd
-- Standard: VHDL-2008
-- Testbench for GPU command streamer

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_cmd_streamer is
end entity tb_cmd_streamer;

architecture sim of tb_cmd_streamer is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Queue grant
    signal queue_valid     : std_logic := '0';
    signal queue_qid       : std_logic_vector(4 downto 0) := (others => '0');
    signal queue_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal queue_ring_size : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_rptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_wptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_accept    : std_logic;
    signal queue_release   : std_logic;
    signal queue_new_rptr  : std_logic_vector(31 downto 0);

    -- DMA read
    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- Command output
    signal cmd_valid  : std_logic;
    signal cmd_header : cmd_header_t;
    signal cmd_data   : std_logic_vector(255 downto 0);
    signal cmd_ready  : std_logic := '0';

    -- DMA error injection
    signal inject_rd_error : std_logic := '0';

    -- Memory model: 256 bytes of command ring data
    type mem_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal mem : mem_t := (others => (others => '0'));

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Helper: build header word [flags:8 | len_dw:8 | engine:8 | opcode:8]
    function make_hdr(opc : std_logic_vector(7 downto 0);
                      eng : std_logic_vector(7 downto 0);
                      len : natural)
        return std_logic_vector is
    begin
        return x"00" & std_logic_vector(to_unsigned(len, 8)) & eng & opc;
    end function;

begin

    clk <= not clk after 5 ns;

    -- Watchdog: kill simulation if it runs too long
    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.cmd_streamer
        generic map (ENGINE_ID => ENGINE_GFXC)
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
            dma_rd_req     => dma_rd_req,
            dma_rd_resp    => dma_rd_resp,
            cmd_valid      => cmd_valid,
            cmd_header     => cmd_header,
            cmd_data       => cmd_data,
            cmd_ready      => cmd_ready
        );

    -- DMA memory model: reads from mem array
    -- Ring base = 0x0 for simplicity (address = offset into mem)
    dma_mem : process(clk)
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
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        -- Write a 32-bit word to memory (little-endian)
        procedure mem_write32(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            mem(addr + 0) <= data(7 downto 0);
            mem(addr + 1) <= data(15 downto 8);
            mem(addr + 2) <= data(23 downto 16);
            mem(addr + 3) <= data(31 downto 24);
        end procedure;

        procedure grant_queue(rp : natural; wp : natural) is
        begin
            queue_valid     <= '1';
            queue_qid       <= "00000";
            queue_ring_base <= (others => '0');
            queue_ring_size <= x"00000100";
            queue_rptr      <= std_logic_vector(to_unsigned(rp, 32));
            queue_wptr      <= std_logic_vector(to_unsigned(wp, 32));
            wait until rising_edge(clk) and queue_accept = '1';
            queue_valid <= '0';
        end procedure;

        -- Wait for queue_release with bounded timeout
        procedure wait_release(expected_rptr : std_logic_vector(31 downto 0);
                              msg : string) is
        begin
            for i in 1 to 200 loop
                wait until rising_edge(clk);
                if queue_release = '1' then
                    check(queue_new_rptr = expected_rptr, msg);
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for release)");
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: NOP execution (1 DWORD)
        -----------------------------------------------------------------
        report "Test: NOP execution";
        mem_write32(0, make_hdr(OPC_NOP, ENGINE_GFXC, 1));
        wait_cycles(1);

        grant_queue(0, 4);
        wait_release(x"00000004", "NOP: rptr advanced to 4");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Multiple NOPs
        -----------------------------------------------------------------
        report "Test: Multiple NOPs";
        mem_write32(0, make_hdr(OPC_NOP, ENGINE_GFXC, 1));
        mem_write32(4, make_hdr(OPC_NOP, ENGINE_GFXC, 1));
        mem_write32(8, make_hdr(OPC_NOP, ENGINE_GFXC, 1));

        grant_queue(0, 12);
        wait_release(x"0000000C", "3 NOPs: rptr = 12");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Command dispatch (SIGNAL_FENCE, 4 DW)
        -----------------------------------------------------------------
        report "Test: SIGNAL_FENCE dispatch";
        mem_write32(0, make_hdr(OPC_SIGNAL_FENCE, ENGINE_GFXC, 4));
        mem_write32(4,  x"AABB0000");
        mem_write32(8,  x"00000001");
        mem_write32(12, x"DEADBEEF");

        grant_queue(0, 16);

        -- Wait for cmd_valid, then check and accept
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if cmd_valid = '1' then
                check(cmd_header.opcode = OPC_SIGNAL_FENCE, "SIGNAL_FENCE opcode");
                check(cmd_header.len_dw = x"04", "SIGNAL_FENCE len_dw = 4");
                check(cmd_data(31 downto 0) = x"AABB0000",
                      "SIGNAL_FENCE payload DW0");
                check(cmd_data(63 downto 32) = x"00000001",
                      "SIGNAL_FENCE payload DW1");
                check(cmd_data(95 downto 64) = x"DEADBEEF",
                      "SIGNAL_FENCE payload DW2");
                cmd_ready <= '1';
                wait until rising_edge(clk);
                cmd_ready <= '0';
                exit;
            end if;
        end loop;

        wait_release(x"00000010", "SIGNAL_FENCE: rptr = 16");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: IB (Indirect Buffer) push/pop
        -----------------------------------------------------------------
        report "Test: Indirect Buffer";
        mem_write32(0, make_hdr(OPC_INDIRECT_BUFFER, ENGINE_GFXC, 4));
        mem_write32(4,  x"00000040");  -- ib_base_lo = 64
        mem_write32(8,  x"00000000");  -- ib_base_hi = 0
        mem_write32(12, x"00000004");  -- ib_size = 4 bytes (one NOP)

        -- IB ring at offset 64: one NOP
        mem_write32(64, make_hdr(OPC_NOP, ENGINE_GFXC, 1));

        -- Main ring continues at offset 16: another NOP
        mem_write32(16, make_hdr(OPC_NOP, ENGINE_GFXC, 1));

        grant_queue(0, 20);
        wait_release(x"00000014", "IB: final rptr = 20");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: DMA read error -> release
        -----------------------------------------------------------------
        report "Test: DMA read error injection";
        mem_write32(0, make_hdr(OPC_SIGNAL_FENCE, ENGINE_GFXC, 4));
        mem_write32(4,  x"00000000");
        mem_write32(8,  x"00000000");
        mem_write32(12, x"00000000");

        inject_rd_error <= '1';
        wait_cycles(1);

        grant_queue(0, 16);

        -- The DMA read error should cause cmd_streamer to go to CS_RELEASE
        -- and pulse queue_release without emitting a command.
        for i in 1 to 200 loop
            wait until rising_edge(clk);
            if queue_release = '1' then
                exit;
            end if;
            check(i < 200, "DMA rd error: timeout waiting for release");
        end loop;
        check(queue_release = '1', "DMA rd error: queue_release pulsed");

        inject_rd_error <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL CMD STREAMER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
