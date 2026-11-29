-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_coalescer.vhd
-- Standard: VHDL-2008
-- Testbench for SM coalescer (sm_coalescer)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_sm_coalescer is
end entity tb_sm_coalescer;

architecture sim of tb_sm_coalescer is

    constant NUM_LANES : positive := 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Request interface
    signal req_valid    : std_logic := '0';
    signal req_addrs    : std_logic_vector(NUM_LANES*64-1 downto 0) := (others => '0');
    signal req_wdata    : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_exec     : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal req_is_write : std_logic := '0';
    signal req_ready    : std_logic;

    -- DMA read channel
    signal coal_rd_req  : dma_rd_req_t;
    signal coal_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal coal_rd_data : std_logic_vector(NUM_LANES*32-1 downto 0);

    -- DMA write channel
    signal coal_wr_req  : dma_wr_req_t;
    signal coal_wr_data : dma_wr_data_t;
    signal coal_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Completion
    signal done_valid : std_logic;
    signal done_fault : std_logic;

    -- Memory model: 64KB byte array
    type mem_t is array (0 to 65535) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -- Test 1: 4 words at 0x1000..0x100F (same 16-byte cache line)
        -- word 0: 0xAAAA0000 at 0x1000 (LE: 00 00 AA AA)
        m(16#1000#) := x"00";
        m(16#1001#) := x"00";
        m(16#1002#) := x"AA";
        m(16#1003#) := x"AA";
        -- word 1: 0xAAAA0001 at 0x1004
        m(16#1004#) := x"01";
        m(16#1005#) := x"00";
        m(16#1006#) := x"AA";
        m(16#1007#) := x"AA";
        -- word 2: 0xAAAA0002 at 0x1008
        m(16#1008#) := x"02";
        m(16#1009#) := x"00";
        m(16#100A#) := x"AA";
        m(16#100B#) := x"AA";
        -- word 3: 0xAAAA0003 at 0x100C
        m(16#100C#) := x"03";
        m(16#100D#) := x"00";
        m(16#100E#) := x"AA";
        m(16#100F#) := x"AA";

        -- Test 2: 4 words at different cache lines
        -- lane 0: 0xBB000000 at 0x1000 (already loaded above, reuse)
        -- lane 1: 0xBB000001 at 0x2000
        m(16#2000#) := x"01";
        m(16#2001#) := x"00";
        m(16#2002#) := x"00";
        m(16#2003#) := x"BB";
        -- lane 2: 0xBB000002 at 0x3000
        m(16#3000#) := x"02";
        m(16#3001#) := x"00";
        m(16#3002#) := x"00";
        m(16#3003#) := x"BB";
        -- lane 3: 0xBB000003 at 0x4000
        m(16#4000#) := x"03";
        m(16#4001#) := x"00";
        m(16#4002#) := x"00";
        m(16#4003#) := x"BB";

        -- Test 4: 8 words at different cache lines for partial exec mask
        -- lane 0..7 at 0x6000..0x6700 (each 0x100 apart = different cache lines)
        for i in 0 to 7 loop
            m(16#6000# + i*16#100# + 0) := std_logic_vector(to_unsigned(i, 8));
            m(16#6000# + i*16#100# + 1) := x"00";
            m(16#6000# + i*16#100# + 2) := x"00";
            m(16#6000# + i*16#100# + 3) := x"CC";
        end loop;

        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- Counter reset strobe (driven by stim, read by dma_resp_p)
    signal cnt_reset    : std_logic := '0';
    -- Read/write request counters (driven only by dma_resp_p)
    signal rd_req_count : natural := 0;
    signal wr_req_count : natural := 0;
    -- Previous-cycle valid for edge detection
    signal rd_valid_prev : std_logic := '0';
    signal wr_valid_prev : std_logic := '0';

    -- Helper: set one lane address in the 1024-bit address vector
    function set_lane_addr(addrs : std_logic_vector;
                           lane  : natural;
                           addr  : std_logic_vector(63 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(addrs'range) := addrs;
    begin
        result(lane*64+63 downto lane*64) := addr;
        return result;
    end function;

    -- Helper: extract 32-bit lane from 512-bit vector
    function get_lane32(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    -- Helper: set one lane write data in the 512-bit wdata vector
    function set_lane_wdata(wdata : std_logic_vector;
                            lane  : natural;
                            val   : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(wdata'range) := wdata;
    begin
        result(lane*32+31 downto lane*32) := val;
        return result;
    end function;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Write responder state machine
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

    dut : entity work.sm_coalescer
        generic map (
            NUM_LANES => NUM_LANES
        )
        port map (
            clk          => clk,
            rst          => rst,
            req_valid    => req_valid,
            req_addrs    => req_addrs,
            req_wdata    => req_wdata,
            req_exec     => req_exec,
            req_is_write => req_is_write,
            req_ready    => req_ready,
            coal_rd_req  => coal_rd_req,
            coal_rd_resp => coal_rd_resp,
            coal_rd_data => coal_rd_data,
            coal_wr_req  => coal_wr_req,
            coal_wr_data => coal_wr_data,
            coal_wr_resp => coal_wr_resp,
            done_valid   => done_valid,
            done_fault   => done_fault
        );

    -- Unified DMA responder: single process drives mem, read resp, write resp
    -- to avoid dual-driver signal conflicts on mem array.
    dma_resp_p : process(clk)
        variable rd_addr_v : natural;
        variable wr_addr_v : natural;
        variable beat      : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            -- Counter reset (driven by stim process via cnt_reset signal)
            if cnt_reset = '1' then
                rd_req_count <= 0;
                wr_req_count <= 0;
            end if;

            -- Edge detection for counting unique DMA transactions
            rd_valid_prev <= coal_rd_req.valid;
            wr_valid_prev <= coal_wr_req.valid;

            -- Default: clear read handshake signals
            coal_rd_resp.ready       <= '0';
            coal_rd_resp.data_valid  <= '0';
            coal_rd_resp.data_last   <= '0';
            coal_rd_resp.rresp_error <= '0';

            -- Read responder: accept request and return 16 bytes from aligned address
            if coal_rd_req.valid = '1' then
                coal_rd_resp.ready <= '1';
                rd_addr_v := to_integer(unsigned(coal_rd_req.addr(15 downto 0)));
                rd_addr_v := rd_addr_v / 16 * 16;  -- align to 16-byte boundary
                for i in 0 to 15 loop
                    if rd_addr_v + i <= 65535 then
                        beat(i*8+7 downto i*8) := mem(rd_addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                coal_rd_resp.data       <= beat;
                coal_rd_resp.data_valid <= '1';
                coal_rd_resp.data_last  <= '1';
                -- Count only rising edge of valid (new transaction)
                if rd_valid_prev = '0' and cnt_reset = '0' then
                    rd_req_count <= rd_req_count + 1;
                end if;
            end if;

            -- Write responder state machine
            case wr_state is
                when WR_IDLE =>
                    coal_wr_resp.req_ready   <= '0';
                    coal_wr_resp.data_ready  <= '0';
                    coal_wr_resp.bresp_valid <= '0';
                    coal_wr_resp.bresp_error <= '0';

                    if coal_wr_req.valid = '1' then
                        coal_wr_resp.req_ready <= '1';
                        wr_addr_v := to_integer(unsigned(coal_wr_req.addr(15 downto 0)));
                        wr_addr_v := wr_addr_v / 16 * 16;
                        wr_addr_s <= wr_addr_v;
                        wr_state  <= WR_WAIT_DATA;
                        -- Count only rising edge of valid (new transaction)
                        if wr_valid_prev = '0' and cnt_reset = '0' then
                            wr_req_count <= wr_req_count + 1;
                        end if;
                    end if;

                when WR_WAIT_DATA =>
                    coal_wr_resp.req_ready   <= '0';
                    coal_wr_resp.data_ready  <= '0';
                    coal_wr_resp.bresp_valid <= '0';

                    if coal_wr_data.valid = '1' then
                        coal_wr_resp.data_ready <= '1';
                        for i in 0 to 15 loop
                            if coal_wr_data.strb(i) = '1' and (wr_addr_s + i) <= 65535 then
                                mem(wr_addr_s + i) <= coal_wr_data.data(i*8+7 downto i*8);
                            end if;
                        end loop;
                        wr_state <= WR_BRESP;
                    end if;

                when WR_BRESP =>
                    coal_wr_resp.req_ready   <= '0';
                    coal_wr_resp.data_ready  <= '0';
                    coal_wr_resp.bresp_valid <= '1';
                    coal_wr_resp.bresp_error <= '0';
                    wr_state <= WR_IDLE;
            end case;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        procedure wait_done(msg : string) is
        begin
            for i in 1 to 2000 loop
                wait until rising_edge(clk);
                if done_valid = '1' then
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for done_valid)");
        end procedure;

        variable v_addrs : std_logic_vector(NUM_LANES*64-1 downto 0);
        variable v_wdata : std_logic_vector(NUM_LANES*32-1 downto 0);
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: 4 contiguous addresses in same cache line -> 1 read
        -----------------------------------------------------------------
        report "Test 1: Coalesced read (4 lanes, same cache line)";

        -- Wait for DUT to be ready
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T1: DUT not ready");

        -- Reset counters
        cnt_reset <= '1';
        wait_cycles(1);
        cnt_reset <= '0';
        wait_cycles(1);

        -- All 4 lanes read from 0x1000..0x100F (same 16-byte line)
        v_addrs := (others => '0');
        v_addrs := set_lane_addr(v_addrs, 0, x"0000000000001000");
        v_addrs := set_lane_addr(v_addrs, 1, x"0000000000001004");
        v_addrs := set_lane_addr(v_addrs, 2, x"0000000000001008");
        v_addrs := set_lane_addr(v_addrs, 3, x"000000000000100C");

        req_valid    <= '1';
        req_addrs    <= v_addrs;
        req_wdata    <= (others => '0');
        req_exec     <= x"000F";  -- lanes 0-3
        req_is_write <= '0';

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_done("T1: coalesced read");

        -- Check: each lane got its correct word
        check(get_lane32(coal_rd_data, 0) = x"AAAA0000",
              "T1: lane 0 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 0))));
        check(get_lane32(coal_rd_data, 1) = x"AAAA0001",
              "T1: lane 1 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 1))));
        check(get_lane32(coal_rd_data, 2) = x"AAAA0002",
              "T1: lane 2 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 2))));
        check(get_lane32(coal_rd_data, 3) = x"AAAA0003",
              "T1: lane 3 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 3))));
        check(done_fault = '0', "T1: unexpected fault");

        -- Only 1 DMA read should have been issued (all 4 in same line)
        wait_cycles(2);
        check(rd_req_count = 1,
              "T1: expected 1 DMA read, got " & integer'image(rd_req_count));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 2: 4 scattered addresses -> 4 separate reads
        -----------------------------------------------------------------
        report "Test 2: Scattered reads (4 lanes, different cache lines)";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T2: DUT not ready");

        cnt_reset <= '1';
        wait_cycles(1);
        cnt_reset <= '0';
        wait_cycles(1);

        -- Each lane at a different cache line
        v_addrs := (others => '0');
        v_addrs := set_lane_addr(v_addrs, 0, x"0000000000001000");
        v_addrs := set_lane_addr(v_addrs, 1, x"0000000000002000");
        v_addrs := set_lane_addr(v_addrs, 2, x"0000000000003000");
        v_addrs := set_lane_addr(v_addrs, 3, x"0000000000004000");

        req_valid    <= '1';
        req_addrs    <= v_addrs;
        req_wdata    <= (others => '0');
        req_exec     <= x"000F";  -- lanes 0-3
        req_is_write <= '0';

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_done("T2: scattered reads");

        -- lane 0 reads from 0x1000: 0xAAAA0000
        check(get_lane32(coal_rd_data, 0) = x"AAAA0000",
              "T2: lane 0 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 0))));
        -- lane 1 reads from 0x2000: 0xBB000001
        check(get_lane32(coal_rd_data, 1) = x"BB000001",
              "T2: lane 1 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 1))));
        -- lane 2 reads from 0x3000: 0xBB000002
        check(get_lane32(coal_rd_data, 2) = x"BB000002",
              "T2: lane 2 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 2))));
        -- lane 3 reads from 0x4000: 0xBB000003
        check(get_lane32(coal_rd_data, 3) = x"BB000003",
              "T2: lane 3 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane32(coal_rd_data, 3))));
        check(done_fault = '0', "T2: unexpected fault");

        -- 4 DMA reads should have been issued
        wait_cycles(2);
        check(rd_req_count = 4,
              "T2: expected 4 DMA reads, got " & integer'image(rd_req_count));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 3: Coalesced write (4 lanes, same cache line)
        -----------------------------------------------------------------
        report "Test 3: Coalesced write (4 lanes, same cache line)";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T3: DUT not ready");

        cnt_reset <= '1';
        wait_cycles(1);
        cnt_reset <= '0';
        wait_cycles(1);

        -- All 4 lanes write to 0x5000..0x500F (same 16-byte line)
        v_addrs := (others => '0');
        v_addrs := set_lane_addr(v_addrs, 0, x"0000000000005000");
        v_addrs := set_lane_addr(v_addrs, 1, x"0000000000005004");
        v_addrs := set_lane_addr(v_addrs, 2, x"0000000000005008");
        v_addrs := set_lane_addr(v_addrs, 3, x"000000000000500C");

        v_wdata := (others => '0');
        v_wdata := set_lane_wdata(v_wdata, 0, x"BBBB0000");
        v_wdata := set_lane_wdata(v_wdata, 1, x"BBBB0001");
        v_wdata := set_lane_wdata(v_wdata, 2, x"BBBB0002");
        v_wdata := set_lane_wdata(v_wdata, 3, x"BBBB0003");

        req_valid    <= '1';
        req_addrs    <= v_addrs;
        req_wdata    <= v_wdata;
        req_exec     <= x"000F";  -- lanes 0-3
        req_is_write <= '1';

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_done("T3: coalesced write");
        wait_cycles(3);

        -- Verify memory at 0x5000..0x500F
        -- word 0 at 0x5000: 0xBBBB0000 (LE: 00 00 BB BB)
        check(mem(16#5000#) = x"00", "T3: byte 0x5000 mismatch");
        check(mem(16#5001#) = x"00", "T3: byte 0x5001 mismatch");
        check(mem(16#5002#) = x"BB", "T3: byte 0x5002 mismatch");
        check(mem(16#5003#) = x"BB", "T3: byte 0x5003 mismatch");
        -- word 1 at 0x5004: 0xBBBB0001 (LE: 01 00 BB BB)
        check(mem(16#5004#) = x"01", "T3: byte 0x5004 mismatch");
        check(mem(16#5005#) = x"00", "T3: byte 0x5005 mismatch");
        check(mem(16#5006#) = x"BB", "T3: byte 0x5006 mismatch");
        check(mem(16#5007#) = x"BB", "T3: byte 0x5007 mismatch");
        -- word 2 at 0x5008: 0xBBBB0002 (LE: 02 00 BB BB)
        check(mem(16#5008#) = x"02", "T3: byte 0x5008 mismatch");
        check(mem(16#5009#) = x"00", "T3: byte 0x5009 mismatch");
        check(mem(16#500A#) = x"BB", "T3: byte 0x500A mismatch");
        check(mem(16#500B#) = x"BB", "T3: byte 0x500B mismatch");
        -- word 3 at 0x500C: 0xBBBB0003 (LE: 03 00 BB BB)
        check(mem(16#500C#) = x"03", "T3: byte 0x500C mismatch");
        check(mem(16#500D#) = x"00", "T3: byte 0x500D mismatch");
        check(mem(16#500E#) = x"BB", "T3: byte 0x500E mismatch");
        check(mem(16#500F#) = x"BB", "T3: byte 0x500F mismatch");

        check(done_fault = '0', "T3: unexpected fault");

        -- Only 1 DMA write should have been issued
        wait_cycles(2);
        check(wr_req_count = 1,
              "T3: expected 1 DMA write, got " & integer'image(wr_req_count));

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 4: Partial exec mask (only lanes 0-7 active)
        -----------------------------------------------------------------
        report "Test 4: Partial exec mask (8 lanes at different lines)";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T4: DUT not ready");

        cnt_reset <= '1';
        wait_cycles(1);
        cnt_reset <= '0';
        wait_cycles(1);

        -- 8 active lanes at different cache lines, lanes 8-15 inactive
        v_addrs := (others => '0');
        for i in 0 to 7 loop
            v_addrs := set_lane_addr(v_addrs, i,
                std_logic_vector(to_unsigned(16#6000# + i*16#100#, 64)));
        end loop;
        -- Set lanes 8-15 to some other address (should be ignored)
        for i in 8 to 15 loop
            v_addrs := set_lane_addr(v_addrs, i, x"000000000000F000");
        end loop;

        req_valid    <= '1';
        req_addrs    <= v_addrs;
        req_wdata    <= (others => '0');
        req_exec     <= x"00FF";  -- only lanes 0-7
        req_is_write <= '0';

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_done("T4: partial exec mask");

        -- Check lanes 0-7 got correct data
        -- Expected: 0xCC000000 + i (constructed via unsigned to avoid integer overflow)
        for i in 0 to 7 loop
            check(get_lane32(coal_rd_data, i) =
                  std_logic_vector(unsigned'(x"CC000000") + to_unsigned(i, 32)),
                  "T4: lane " & integer'image(i) & " data mismatch, got 0x" &
                  to_hstring(unsigned(get_lane32(coal_rd_data, i))));
        end loop;
        check(done_fault = '0', "T4: unexpected fault");

        -- 8 DMA reads should have been issued (8 different cache lines)
        wait_cycles(2);
        check(rd_req_count = 8,
              "T4: expected 8 DMA reads, got " & integer'image(rd_req_count));

        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL SM_COALESCER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
