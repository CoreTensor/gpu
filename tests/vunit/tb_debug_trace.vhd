-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_debug_trace.vhd
-- Standard: VHDL-2008
-- Testbench for GPU debug trace and performance counters

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_debug_trace is
end entity tb_debug_trace;

architecture sim of tb_debug_trace is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Control
    signal ctrl_enable    : std_logic := '0';
    signal ctrl_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal ctrl_ring_size : std_logic_vector(31 downto 0) := (others => '0');

    -- Trace event input
    signal evt_valid  : std_logic := '0';
    signal evt_vmid   : std_logic_vector(3 downto 0)  := (others => '0');
    signal evt_engine : std_logic_vector(7 downto 0)  := (others => '0');
    signal evt_pc     : std_logic_vector(31 downto 0) := (others => '0');
    signal evt_opcode : std_logic_vector(7 downto 0)  := (others => '0');

    -- Performance counter pulses
    signal cnt_cycle     : std_logic := '0';
    signal cnt_dispatch  : std_logic := '0';
    signal cnt_wave_done : std_logic := '0';
    signal cnt_stall     : std_logic := '0';
    signal cnt_fence_sig : std_logic := '0';

    -- Performance counter outputs
    signal perf_cycles     : std_logic_vector(63 downto 0);
    signal perf_dispatches : std_logic_vector(31 downto 0);
    signal perf_waves_done : std_logic_vector(31 downto 0);
    signal perf_stalls     : std_logic_vector(63 downto 0);
    signal perf_fences     : std_logic_vector(31 downto 0);

    -- DMA write
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Debug knobs
    signal knob_single_sm   : std_logic := '0';
    signal knob_single_wave : std_logic := '0';
    signal knob_no_diverge  : std_logic := '0';

    -- Status
    signal busy : std_logic;

    -- Memory model (4KB)
    constant MEM_SIZE : natural := 4096;
    type mem_t is array(0 to MEM_SIZE - 1) of std_logic_vector(7 downto 0);
    signal mem : mem_t := (others => (others => '0'));

    -- Track DMA write activity (only stim process drives this)
    signal dma_write_count : natural := 0;

    -- DMA error injection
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

    dut : entity work.debug_trace
        port map (
            clk              => clk,
            rst              => rst,
            ctrl_enable      => ctrl_enable,
            ctrl_ring_base   => ctrl_ring_base,
            ctrl_ring_size   => ctrl_ring_size,
            evt_valid        => evt_valid,
            evt_vmid         => evt_vmid,
            evt_engine       => evt_engine,
            evt_pc           => evt_pc,
            evt_opcode       => evt_opcode,
            cnt_cycle        => cnt_cycle,
            cnt_dispatch     => cnt_dispatch,
            cnt_wave_done    => cnt_wave_done,
            cnt_stall        => cnt_stall,
            cnt_fence_sig    => cnt_fence_sig,
            perf_cycles      => perf_cycles,
            perf_dispatches  => perf_dispatches,
            perf_waves_done  => perf_waves_done,
            perf_stalls      => perf_stalls,
            perf_fences      => perf_fences,
            dma_wr_req       => dma_wr_req,
            dma_wr_data      => dma_wr_data,
            dma_wr_resp      => dma_wr_resp,
            knob_single_sm   => knob_single_sm,
            knob_single_wave => knob_single_wave,
            knob_no_diverge  => knob_no_diverge,
            busy             => busy
        );

    -- DMA write responder: handles split address/data/response phases
    -- Uses a simple FSM to match the DUT's split-phase protocol.
    wr_resp : process(clk)
        type resp_state_t is (RESP_WAIT_REQ, RESP_WAIT_DATA, RESP_BRESP);
        variable rstate : resp_state_t := RESP_WAIT_REQ;
        variable addr_v   : natural;
        variable addr_lat : std_logic_vector(63 downto 0) := (others => '0');
    begin
        if rising_edge(clk) then
            dma_wr_resp.req_ready   <= '0';
            dma_wr_resp.data_ready  <= '0';
            dma_wr_resp.bresp_valid <= '0';

            case rstate is
                when RESP_WAIT_REQ =>
                    if dma_wr_req.valid = '1' then
                        dma_wr_resp.req_ready <= '1';
                        addr_lat := dma_wr_req.addr;
                        dma_write_count <= dma_write_count + 1;
                        rstate := RESP_WAIT_DATA;
                    end if;

                when RESP_WAIT_DATA =>
                    if dma_wr_data.valid = '1' then
                        addr_v := to_integer(unsigned(addr_lat(11 downto 0)));
                        for i in 0 to 15 loop
                            if dma_wr_data.strb(i) = '1' and (addr_v + i) < MEM_SIZE then
                                mem(addr_v + i) <= dma_wr_data.data(i*8+7 downto i*8);
                            end if;
                        end loop;
                        dma_wr_resp.data_ready  <= '1';
                        rstate := RESP_BRESP;
                    end if;

                when RESP_BRESP =>
                    dma_wr_resp.bresp_valid <= '1';
                    dma_wr_resp.bresp_error <= inject_wr_error;
                    rstate := RESP_WAIT_REQ;
            end case;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        impure function mem_read8(addr : natural) return std_logic_vector is
        begin
            return mem(addr);
        end function;

        impure function mem_read32(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(31 downto 0);
        begin
            for i in 0 to 3 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        procedure send_event(vmid   : std_logic_vector(3 downto 0);
                             engine : std_logic_vector(7 downto 0);
                             pc     : std_logic_vector(31 downto 0);
                             opcode : std_logic_vector(7 downto 0)) is
        begin
            evt_valid  <= '1';
            evt_vmid   <= vmid;
            evt_engine <= engine;
            evt_pc     <= pc;
            evt_opcode <= opcode;
            wait until rising_edge(clk);
            evt_valid  <= '0';
        end procedure;

        procedure wait_not_busy(msg : string) is
        begin
            for i in 1 to 200 loop
                wait until rising_edge(clk);
                if busy = '0' then
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for busy=0)");
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Performance counters increment
        -----------------------------------------------------------------
        report "Test 1: Performance counters increment";

        -- Drive cnt_cycle = '1' for 10 cycles
        cnt_cycle <= '1';
        for i in 1 to 10 loop
            wait until rising_edge(clk);
        end loop;
        cnt_cycle <= '0';

        -- Pulse cnt_dispatch 3 times
        for i in 1 to 3 loop
            cnt_dispatch <= '1';
            wait until rising_edge(clk);
            cnt_dispatch <= '0';
            wait until rising_edge(clk);
        end loop;

        -- Pulse cnt_wave_done 2 times
        for i in 1 to 2 loop
            cnt_wave_done <= '1';
            wait until rising_edge(clk);
            cnt_wave_done <= '0';
            wait until rising_edge(clk);
        end loop;

        -- Pulse cnt_stall 5 times
        for i in 1 to 5 loop
            cnt_stall <= '1';
            wait until rising_edge(clk);
            cnt_stall <= '0';
            wait until rising_edge(clk);
        end loop;

        -- Pulse cnt_fence_sig 1 time
        cnt_fence_sig <= '1';
        wait until rising_edge(clk);
        cnt_fence_sig <= '0';
        wait until rising_edge(clk);

        -- Extra cycle for output to update
        wait_cycles(1);

        check(unsigned(perf_cycles) >= 10,
              "Test1: perf_cycles >= 10, got " & integer'image(to_integer(unsigned(perf_cycles))));
        check(perf_dispatches = x"00000003",
              "Test1: perf_dispatches = 3");
        check(perf_waves_done = x"00000002",
              "Test1: perf_waves_done = 2");
        check(unsigned(perf_stalls) = 5,
              "Test1: perf_stalls = 5");
        check(perf_fences = x"00000001",
              "Test1: perf_fences = 1");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Trace event write
        -----------------------------------------------------------------
        report "Test 2: Trace event write";

        ctrl_enable    <= '1';
        ctrl_ring_base <= x"0000000000000000";
        ctrl_ring_size <= x"00001000";  -- 4KB

        wait_cycles(1);

        -- Send event: vmid=0xA, engine=0x02, pc=0x12345678, opcode=0x30
        send_event(x"A", x"02", x"12345678", x"30");

        -- Wait for DMA write to complete
        wait_not_busy("Test2: DMA write");
        wait_cycles(2);

        -- Check memory at offset 0
        -- Trace entry packed format (little-endian bytes):
        --   byte 0: [3:0]=vmid=0xA, [7:4]=0  => 0x0A
        --   byte 1: engine=0x02
        --   byte 2: opcode=0x30
        --   byte 3: reserved=0x00
        --   bytes 4-7: pc=0x12345678 (little-endian)
        check(mem_read8(0) = x"0A",
              "Test2: byte 0 vmid=0xA");
        check(mem_read8(1) = x"02",
              "Test2: byte 1 engine=0x02");
        check(mem_read8(2) = x"30",
              "Test2: byte 2 opcode=0x30");
        check(mem_read8(3) = x"00",
              "Test2: byte 3 reserved=0x00");
        check(mem_read32(4) = x"12345678",
              "Test2: bytes 4-7 pc=0x12345678");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Multiple events with wptr advance
        -----------------------------------------------------------------
        report "Test 3: Multiple events with wptr advance";

        -- Reset DUT to start wptr from 0
        rst <= '1';
        wait_cycles(3);
        rst <= '0';
        wait_cycles(2);

        ctrl_enable    <= '1';
        ctrl_ring_base <= x"0000000000000000";
        ctrl_ring_size <= x"00001000";

        wait_cycles(1);

        -- Send 3 events
        -- Event 0
        send_event(x"1", x"00", x"AAAA0000", x"01");
        wait_not_busy("Test3: event 0");
        wait_cycles(1);

        -- Event 1
        send_event(x"2", x"01", x"BBBB0000", x"02");
        wait_not_busy("Test3: event 1");
        wait_cycles(1);

        -- Event 2
        send_event(x"3", x"02", x"CCCC0000", x"03");
        wait_not_busy("Test3: event 2");
        wait_cycles(2);

        -- Verify each lands at offset 0, 8, 16 (8 bytes apart)
        -- Event 0 at offset 0: vmid=1
        check(mem_read8(0)(3 downto 0) = x"1",
              "Test3: event 0 vmid at offset 0");
        check(mem_read8(1) = x"00",
              "Test3: event 0 engine at offset 1");
        check(mem_read32(4) = x"AAAA0000",
              "Test3: event 0 pc at offset 4");

        -- Event 1 at offset 8: vmid=2
        check(mem_read8(8)(3 downto 0) = x"2",
              "Test3: event 1 vmid at offset 8");
        check(mem_read8(9) = x"01",
              "Test3: event 1 engine at offset 9");
        check(mem_read32(12) = x"BBBB0000",
              "Test3: event 1 pc at offset 12");

        -- Event 2 at offset 16: vmid=3
        check(mem_read8(16)(3 downto 0) = x"3",
              "Test3: event 2 vmid at offset 16");
        check(mem_read8(17) = x"02",
              "Test3: event 2 engine at offset 17");
        check(mem_read32(20) = x"CCCC0000",
              "Test3: event 2 pc at offset 20");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Trace disabled - no DMA writes
        -----------------------------------------------------------------
        report "Test 4: Trace disabled - no DMA writes";

        -- Reset DUT
        rst <= '1';
        wait_cycles(3);
        rst <= '0';
        wait_cycles(2);

        ctrl_enable <= '0';
        ctrl_ring_base <= x"0000000000000000";
        ctrl_ring_size <= x"00001000";

        -- Record current write count
        wait_cycles(1);

        -- Send event
        send_event(x"F", x"FF", x"DEADBEEF", x"99");

        -- Wait a few cycles
        wait_cycles(10);

        -- Verify no DMA write was issued
        check(busy = '0', "Test4: busy stays 0 when disabled");
        check(dma_wr_req.valid = '0', "Test4: no DMA req when disabled");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: DMA write error stops further tracing
        -----------------------------------------------------------------
        report "Test 5: DMA write error stops tracing";

        -- Reset DUT
        rst <= '1';
        wait_cycles(3);
        rst <= '0';
        wait_cycles(2);

        ctrl_enable    <= '1';
        ctrl_ring_base <= x"0000000000000000";
        ctrl_ring_size <= x"00001000";
        wait_cycles(1);

        -- Enable write error injection and send an event
        inject_wr_error <= '1';
        send_event(x"5", x"05", x"55550000", x"55");
        wait_not_busy("Test5: DMA write with error");
        wait_cycles(2);

        inject_wr_error <= '0';

        -- Now send another event -- it should NOT be traced (trace_err_r is set)
        -- Record DMA write count before the second event
        wait_cycles(1);

        send_event(x"6", x"06", x"66660000", x"66");
        wait_cycles(10);

        -- busy should remain 0 because trace_err_r blocks new events
        check(busy = '0', "Test5: busy stays 0 after trace error");
        check(dma_wr_req.valid = '0', "Test5: no DMA req after trace error");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL DEBUG TRACE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
