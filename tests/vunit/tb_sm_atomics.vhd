-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_atomics.vhd
-- Standard: VHDL-2008
-- Testbench for SM Atomics Unit (sm_atomics)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_sm_atomics is
end entity tb_sm_atomics;

architecture sim of tb_sm_atomics is

    constant NUM_LANES : positive := 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Request interface
    signal req_valid : std_logic := '0';
    signal req_op    : std_logic_vector(7 downto 0) := (others => '0');
    signal req_addrs : std_logic_vector(NUM_LANES*64-1 downto 0) := (others => '0');
    signal req_data  : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_cmp   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_exec  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal req_ready : std_logic;

    -- Response interface
    signal resp_valid : std_logic;
    signal resp_data  : std_logic_vector(NUM_LANES*32-1 downto 0);

    -- DMA channels
    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Memory model: 64KB byte array
    type mem_t is array (0 to 65535) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -- Test 1: 0x1000 = 100 (0x00000064) little-endian
        m(16#1000#) := x"64";
        m(16#1001#) := x"00";
        m(16#1002#) := x"00";
        m(16#1003#) := x"00";

        -- Test 2: 0x2000 = 0 (already zero)

        -- Test 3: 0x3000 = 0x0000AAAA little-endian
        m(16#3000#) := x"AA";
        m(16#3001#) := x"AA";
        m(16#3002#) := x"00";
        m(16#3003#) := x"00";

        -- Test 4: 0x4000 = 0x00001111 little-endian
        m(16#4000#) := x"11";
        m(16#4001#) := x"11";
        m(16#4002#) := x"00";
        m(16#4003#) := x"00";

        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- Helper: set a 64-bit address for a given lane in the 1024-bit address vector
    function set_lane_addr64(lane : natural; addr : std_logic_vector(63 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(NUM_LANES*64-1 downto 0) := (others => '0');
    begin
        result(lane*64+63 downto lane*64) := addr;
        return result;
    end function;

    -- Helper: set a 32-bit value for a given lane in a 512-bit data vector
    function set_lane_data32(lane : natural; val : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    begin
        result(lane*32+31 downto lane*32) := val;
        return result;
    end function;

    -- Helper: extract 32-bit lane from a wide vector
    function get_lane32(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    signal inject_rd_error : std_logic := '0';
    signal inject_wr_error : std_logic := '0';

    -- Write responder state machine types
    type wr_state_t is (WR_IDLE, WR_WAIT_DATA, WR_BRESP);
    signal wr_state  : wr_state_t := WR_IDLE;
    signal wr_addr_s : natural range 0 to 65535 := 0;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_atomics
        generic map (
            NUM_LANES => NUM_LANES
        )
        port map (
            clk         => clk,
            rst         => rst,
            req_valid   => req_valid,
            req_op      => req_op,
            req_addrs   => req_addrs,
            req_data    => req_data,
            req_cmp     => req_cmp,
            req_exec    => req_exec,
            req_ready   => req_ready,
            resp_valid  => resp_valid,
            resp_data   => resp_data,
            dma_rd_req  => dma_rd_req,
            dma_rd_resp => dma_rd_resp,
            dma_wr_req  => dma_wr_req,
            dma_wr_data => dma_wr_data,
            dma_wr_resp => dma_wr_resp
        );

    -- Unified DMA responder: single process drives mem, dma_rd_resp, dma_wr_resp
    -- to avoid dual-driver signal conflicts on mem array.
    dma_resp_p : process(clk)
        variable rd_addr_v : natural;
        variable wr_addr_v : natural;
        variable beat      : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            -- Default: clear read handshake signals
            dma_rd_resp.ready       <= '0';
            dma_rd_resp.data_valid  <= '0';
            dma_rd_resp.data_last   <= '0';
            dma_rd_resp.rresp_error <= '0';

            -- Read responder: accept + immediate data
            if dma_rd_req.valid = '1' then
                dma_rd_resp.ready <= '1';
                if inject_rd_error = '1' then
                    dma_rd_resp.rresp_error <= '1';
                end if;
                rd_addr_v := to_integer(unsigned(dma_rd_req.addr(15 downto 0)));
                rd_addr_v := rd_addr_v / 16 * 16;  -- align to 16
                for i in 0 to 15 loop
                    if rd_addr_v + i <= 65535 then
                        beat(i*8+7 downto i*8) := mem(rd_addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                dma_rd_resp.data       <= beat;
                dma_rd_resp.data_valid <= '1';
                dma_rd_resp.data_last  <= '1';
            end if;

            -- Write responder state machine
            case wr_state is
                when WR_IDLE =>
                    dma_wr_resp.req_ready   <= '0';
                    dma_wr_resp.data_ready  <= '0';
                    dma_wr_resp.bresp_valid <= '0';
                    dma_wr_resp.bresp_error <= '0';

                    if dma_wr_req.valid = '1' then
                        dma_wr_resp.req_ready <= '1';
                        wr_addr_v := to_integer(unsigned(dma_wr_req.addr(15 downto 0)));
                        wr_addr_v := wr_addr_v / 16 * 16;
                        wr_addr_s <= wr_addr_v;
                        wr_state  <= WR_WAIT_DATA;
                    end if;

                when WR_WAIT_DATA =>
                    dma_wr_resp.req_ready   <= '0';
                    dma_wr_resp.data_ready  <= '0';
                    dma_wr_resp.bresp_valid <= '0';

                    if dma_wr_data.valid = '1' then
                        dma_wr_resp.data_ready <= '1';
                        for i in 0 to 15 loop
                            if dma_wr_data.strb(i) = '1' and (wr_addr_s + i) <= 65535 then
                                mem(wr_addr_s + i) <= dma_wr_data.data(i*8+7 downto i*8);
                            end if;
                        end loop;
                        wr_state <= WR_BRESP;
                    end if;

                when WR_BRESP =>
                    dma_wr_resp.req_ready   <= '0';
                    dma_wr_resp.data_ready  <= '0';
                    dma_wr_resp.bresp_valid <= '1';
                    dma_wr_resp.bresp_error <= inject_wr_error;
                    wr_state <= WR_IDLE;
            end case;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        procedure wait_resp(msg : string) is
        begin
            for i in 1 to 2000 loop
                wait until rising_edge(clk);
                if resp_valid = '1' then
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for resp_valid)");
        end procedure;

        procedure wait_ready(msg : string) is
        begin
            for i in 1 to 100 loop
                wait until rising_edge(clk);
                exit when req_ready = '1';
            end loop;
            check(req_ready = '1', msg & ": DUT not ready");
        end procedure;

        -- Read 4 bytes from mem (little-endian) as 32-bit SLV
        impure function mem_read32(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(31 downto 0);
        begin
            result(7 downto 0)   := mem(addr);
            result(15 downto 8)  := mem(addr + 1);
            result(23 downto 16) := mem(addr + 2);
            result(31 downto 24) := mem(addr + 3);
            return result;
        end function;

        variable v_addrs : std_logic_vector(NUM_LANES*64-1 downto 0);
        variable v_data  : std_logic_vector(NUM_LANES*32-1 downto 0);
        variable v_cmp   : std_logic_vector(NUM_LANES*32-1 downto 0);
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: ATOM_ADD single lane
        -----------------------------------------------------------------
        report "Test 1: ATOM_ADD single lane";

        wait_ready("T1");

        -- Lane 0: addr=0x1000, add_value=50 (0x00000032)
        v_addrs := set_lane_addr64(0, x"0000000000001000");
        v_data  := set_lane_data32(0, x"00000032");
        v_cmp   := (others => '0');

        req_valid <= '1';
        req_op    <= ISA_ATOM_ADD;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"0001";

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T1: ATOM_ADD single lane");

        -- resp_data lane 0 = 100 (old value returned)
        check(get_lane32(resp_data, 0) = x"00000064",
              "T1: lane 0 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 0))));

        -- Allow write to complete in memory
        wait_cycles(5);

        -- memory at 0x1000 = 150 (100 + 50 = 0x00000096)
        check(mem_read32(16#1000#) = x"00000096",
              "T1: memory mismatch, got 0x" &
              to_hstring(unsigned(mem_read32(16#1000#))));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 2: ATOM_ADD multiple lanes (same address)
        -----------------------------------------------------------------
        report "Test 2: ATOM_ADD multiple lanes (same address)";

        wait_ready("T2");

        -- Pre-load memory at 0x2000 = 0 (already zero from init)

        -- 4 lanes all at address 0x2000, add values = 1, 2, 3, 4
        v_addrs := (others => '0');
        v_addrs(0*64+63 downto 0*64) := x"0000000000002000";
        v_addrs(1*64+63 downto 1*64) := x"0000000000002000";
        v_addrs(2*64+63 downto 2*64) := x"0000000000002000";
        v_addrs(3*64+63 downto 3*64) := x"0000000000002000";

        v_data := (others => '0');
        v_data(0*32+31 downto 0*32) := x"00000001";
        v_data(1*32+31 downto 1*32) := x"00000002";
        v_data(2*32+31 downto 2*32) := x"00000003";
        v_data(3*32+31 downto 3*32) := x"00000004";

        v_cmp := (others => '0');

        req_valid <= '1';
        req_op    <= ISA_ATOM_ADD;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"000F";  -- lanes 0-3

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T2: ATOM_ADD multi-lane");

        -- Serial: lane 0 reads 0, writes 1. Lane 1 reads 1, writes 3.
        --         Lane 2 reads 3, writes 6. Lane 3 reads 6, writes 10.
        check(get_lane32(resp_data, 0) = x"00000000",
              "T2: lane 0 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 0))));
        check(get_lane32(resp_data, 1) = x"00000001",
              "T2: lane 1 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 1))));
        check(get_lane32(resp_data, 2) = x"00000003",
              "T2: lane 2 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 2))));
        check(get_lane32(resp_data, 3) = x"00000006",
              "T2: lane 3 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 3))));

        wait_cycles(5);

        -- memory at 0x2000 = 10 (0+1+2+3+4 = 0x0000000A)
        check(mem_read32(16#2000#) = x"0000000A",
              "T2: memory mismatch, got 0x" &
              to_hstring(unsigned(mem_read32(16#2000#))));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 3: ATOM_CAS success
        -----------------------------------------------------------------
        report "Test 3: ATOM_CAS success";

        wait_ready("T3");

        -- Lane 0: addr=0x3000, cmp_value=0xAAAA, new_value=0xBBBB
        v_addrs := set_lane_addr64(0, x"0000000000003000");
        v_data  := set_lane_data32(0, x"0000BBBB");  -- new_value
        v_cmp   := set_lane_data32(0, x"0000AAAA");  -- compare_value

        req_valid <= '1';
        req_op    <= ISA_ATOM_CAS;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"0001";

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T3: ATOM_CAS success");

        -- resp_data lane 0 = 0xAAAA (old value)
        check(get_lane32(resp_data, 0) = x"0000AAAA",
              "T3: lane 0 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 0))));

        wait_cycles(5);

        -- memory at 0x3000 = 0xBBBB (CAS succeeded: old == cmp)
        check(mem_read32(16#3000#) = x"0000BBBB",
              "T3: memory mismatch, got 0x" &
              to_hstring(unsigned(mem_read32(16#3000#))));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 4: ATOM_CAS failure
        -----------------------------------------------------------------
        report "Test 4: ATOM_CAS failure";

        wait_ready("T4");

        -- Lane 0: addr=0x4000, cmp_value=0x2222, new_value=0x3333
        v_addrs := set_lane_addr64(0, x"0000000000004000");
        v_data  := set_lane_data32(0, x"00003333");  -- new_value
        v_cmp   := set_lane_data32(0, x"00002222");  -- compare_value (does not match 0x1111)

        req_valid <= '1';
        req_op    <= ISA_ATOM_CAS;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"0001";

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T4: ATOM_CAS failure");

        -- resp_data lane 0 = 0x1111 (old value)
        check(get_lane32(resp_data, 0) = x"00001111",
              "T4: lane 0 old value mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(resp_data, 0))));

        wait_cycles(5);

        -- memory at 0x4000 = 0x1111 (CAS failed: old != cmp, value unchanged)
        check(mem_read32(16#4000#) = x"00001111",
              "T4: memory mismatch, got 0x" &
              to_hstring(unsigned(mem_read32(16#4000#))));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 5: DMA read error during atomic
        -----------------------------------------------------------------
        report "Test 5: DMA read error during atomic";
        wait_ready("T5");
        inject_rd_error <= '1';
        v_addrs := set_lane_addr64(0, x"0000000000001000");
        v_data  := set_lane_data32(0, x"00000001");
        v_cmp   := (others => '0');
        req_valid <= '1';
        req_op    <= ISA_ATOM_ADD;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"0001";
        wait until rising_edge(clk);
        req_valid <= '0';
        wait_resp("T5: DMA read error");
        -- AT_FAULT should have pulsed resp_valid with zero data
        inject_rd_error <= '0';
        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 6: DMA write error during atomic
        -----------------------------------------------------------------
        report "Test 6: DMA write error during atomic";
        wait_ready("T6");
        inject_wr_error <= '1';
        v_addrs := set_lane_addr64(0, x"0000000000005000");
        v_data  := set_lane_data32(0, x"00000001");
        v_cmp   := (others => '0');
        req_valid <= '1';
        req_op    <= ISA_ATOM_ADD;
        req_addrs <= v_addrs;
        req_data  <= v_data;
        req_cmp   <= v_cmp;
        req_exec  <= x"0001";
        wait until rising_edge(clk);
        req_valid <= '0';
        wait_resp("T6: DMA write error");
        inject_wr_error <= '0';
        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL SM_ATOMICS TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
