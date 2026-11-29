-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_lsu.vhd
-- Standard: VHDL-2008
-- Testbench for SM Load/Store Unit (sm_lsu)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_sm_lsu is
end entity tb_sm_lsu;

architecture sim of tb_sm_lsu is

    constant NUM_LANES : positive := 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Request interface
    signal req_valid   : std_logic := '0';
    signal req_op      : std_logic_vector(7 downto 0) := (others => '0');
    signal req_rd_idx  : std_logic_vector(5 downto 0) := (others => '0');
    signal req_base    : std_logic_vector(63 downto 0) := (others => '0');
    signal req_size    : std_logic_vector(63 downto 0) := (others => '0');
    signal req_offsets : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_wdata   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_exec    : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal req_ready   : std_logic;

    -- Response interface
    signal resp_valid  : std_logic;
    signal resp_data   : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal resp_rd_idx : std_logic_vector(5 downto 0);
    signal resp_fault  : std_logic;

    -- DMA channels
    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Scoreboard interface
    signal sb_set_valid : std_logic;
    signal sb_set_mask  : std_logic_vector(63 downto 0);
    signal sb_clr_valid : std_logic;
    signal sb_clr_mask  : std_logic_vector(63 downto 0);

    -- Memory model: 64KB byte array
    type mem_t is array (0 to 65535) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -- Test 1: 4 bytes at 0x1000 = DEADBEEF (little-endian)
        m(16#1000#) := x"EF";
        m(16#1001#) := x"BE";
        m(16#1002#) := x"AD";
        m(16#1003#) := x"DE";

        -- Test 2: 4 words at 0x2000..0x200F
        -- i=0: 0xA000_0000 at 0x2000
        m(16#2000#) := x"00";
        m(16#2001#) := x"00";
        m(16#2002#) := x"00";
        m(16#2003#) := x"A0";
        -- i=1: 0xA000_0001 at 0x2004
        m(16#2004#) := x"01";
        m(16#2005#) := x"00";
        m(16#2006#) := x"00";
        m(16#2007#) := x"A0";
        -- i=2: 0xA000_0002 at 0x2008
        m(16#2008#) := x"02";
        m(16#2009#) := x"00";
        m(16#200A#) := x"00";
        m(16#200B#) := x"A0";
        -- i=3: 0xA000_0003 at 0x200C
        m(16#200C#) := x"03";
        m(16#200D#) := x"00";
        m(16#200E#) := x"00";
        m(16#200F#) := x"A0";

        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- Helper: extract 32-bit lane from 512-bit vector
    function get_lane(data : std_logic_vector; lane : natural) return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    -- Helper: build 512-bit offset vector with specified lane offsets
    function set_lane_offset(offsets : std_logic_vector;
                             lane    : natural;
                             val     : unsigned(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(offsets'range) := offsets;
    begin
        result(lane*32+31 downto lane*32) := std_logic_vector(val);
        return result;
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

    dut : entity work.sm_lsu
        generic map (
            NUM_LANES => NUM_LANES
        )
        port map (
            clk          => clk,
            rst          => rst,
            req_valid    => req_valid,
            req_op       => req_op,
            req_rd_idx   => req_rd_idx,
            req_base     => req_base,
            req_size     => req_size,
            req_offsets  => req_offsets,
            req_wdata    => req_wdata,
            req_exec     => req_exec,
            req_ready    => req_ready,
            resp_valid   => resp_valid,
            resp_data    => resp_data,
            resp_rd_idx  => resp_rd_idx,
            resp_fault   => resp_fault,
            dma_rd_req   => dma_rd_req,
            dma_rd_resp  => dma_rd_resp,
            dma_wr_req   => dma_wr_req,
            dma_wr_data  => dma_wr_data,
            dma_wr_resp  => dma_wr_resp,
            sb_set_valid => sb_set_valid,
            sb_set_mask  => sb_set_mask,
            sb_clr_valid => sb_clr_valid,
            sb_clr_mask  => sb_clr_mask
        );

    -- Unified DMA responder: single process drives mem, dma_rd_resp, dma_wr_resp
    -- to avoid dual-driver signal conflicts on mem array.
    -- Uses a small state machine for the write channel.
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

            -- Read responder: combinational accept + immediate data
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
                    dma_wr_resp.req_ready  <= '0';
                    dma_wr_resp.data_ready <= '0';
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

        variable v_offsets : std_logic_vector(NUM_LANES*32-1 downto 0);
        variable v_wdata   : std_logic_vector(NUM_LANES*32-1 downto 0);
        variable v_sb_mask : std_logic_vector(63 downto 0);
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: LDW from single lane
        -----------------------------------------------------------------
        report "Test 1: LDW from single lane";

        -- Wait for DUT to be ready
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T1: DUT not ready");

        v_offsets := (others => '0');
        req_valid   <= '1';
        req_op      <= ISA_LDW;
        req_rd_idx  <= "000101";  -- rd 5
        req_base    <= x"0000000000001000";
        req_size    <= x"0000000000010000";  -- 64KB
        req_offsets <= v_offsets;
        req_wdata   <= (others => '0');
        req_exec    <= x"0001";  -- only lane 0

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T1: LDW single lane");

        -- resp_valid is a one-cycle pulse; check data in the same cycle
        -- wait_resp returns on the clock edge where resp_valid='1',
        -- so resp_data/resp_fault are valid now (same delta cycle).
        check(get_lane(resp_data, 0) = x"DEADBEEF",
              "T1: lane 0 data mismatch, got 0x" &
              to_hstring(unsigned(get_lane(resp_data, 0))));
        check(resp_fault = '0', "T1: unexpected fault");
        check(resp_rd_idx = "000101", "T1: rd_idx mismatch");

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 2: LDW from multiple lanes
        -----------------------------------------------------------------
        report "Test 2: LDW from multiple lanes";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T2: DUT not ready");

        v_offsets := (others => '0');
        v_offsets := set_lane_offset(v_offsets, 0, to_unsigned(0, 32));
        v_offsets := set_lane_offset(v_offsets, 1, to_unsigned(4, 32));
        v_offsets := set_lane_offset(v_offsets, 2, to_unsigned(8, 32));
        v_offsets := set_lane_offset(v_offsets, 3, to_unsigned(12, 32));

        req_valid   <= '1';
        req_op      <= ISA_LDW;
        req_rd_idx  <= "001010";  -- rd 10
        req_base    <= x"0000000000002000";
        req_size    <= x"0000000000010000";
        req_offsets <= v_offsets;
        req_wdata   <= (others => '0');
        req_exec    <= x"000F";  -- lanes 0-3

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T2: LDW multi-lane");

        check(get_lane(resp_data, 0) = x"A0000000",
              "T2: lane 0 mismatch, got 0x" &
              to_hstring(unsigned(get_lane(resp_data, 0))));
        check(get_lane(resp_data, 1) = x"A0000001",
              "T2: lane 1 mismatch, got 0x" &
              to_hstring(unsigned(get_lane(resp_data, 1))));
        check(get_lane(resp_data, 2) = x"A0000002",
              "T2: lane 2 mismatch, got 0x" &
              to_hstring(unsigned(get_lane(resp_data, 2))));
        check(get_lane(resp_data, 3) = x"A0000003",
              "T2: lane 3 mismatch, got 0x" &
              to_hstring(unsigned(get_lane(resp_data, 3))));
        check(resp_fault = '0', "T2: unexpected fault");

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 3: STW to single lane
        -----------------------------------------------------------------
        report "Test 3: STW to single lane";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T3: DUT not ready");

        v_offsets := (others => '0');
        v_wdata   := (others => '0');
        v_wdata(31 downto 0) := x"CAFEBABE";

        req_valid   <= '1';
        req_op      <= ISA_STW;
        req_rd_idx  <= "000000";
        req_base    <= x"0000000000003000";
        req_size    <= x"0000000000010000";
        req_offsets <= v_offsets;
        req_wdata   <= v_wdata;
        req_exec    <= x"0001";

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T3: STW single lane");
        wait_cycles(3);

        -- Check memory at 0x3000: little-endian CAFEBABE = BE BA FE CA
        check(mem(16#3000#) = x"BE", "T3: byte 0 mismatch");
        check(mem(16#3001#) = x"BA", "T3: byte 1 mismatch");
        check(mem(16#3002#) = x"FE", "T3: byte 2 mismatch");
        check(mem(16#3003#) = x"CA", "T3: byte 3 mismatch");

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 4: OOB access -> fault
        -----------------------------------------------------------------
        report "Test 4: OOB access -> fault";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T4: DUT not ready");

        v_offsets := (others => '0');
        v_offsets := set_lane_offset(v_offsets, 0, to_unsigned(16#20#, 32));

        req_valid   <= '1';
        req_op      <= ISA_LDW;
        req_rd_idx  <= "000011";  -- rd 3
        req_base    <= x"0000000000004000";
        req_size    <= x"0000000000000010";  -- only 16 bytes
        req_offsets <= v_offsets;
        req_wdata   <= (others => '0');
        req_exec    <= x"0001";

        wait until rising_edge(clk);
        req_valid <= '0';

        wait_resp("T4: OOB access");

        check(resp_fault = '1', "T4: expected fault but got none");

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 5: Scoreboard signals
        -----------------------------------------------------------------
        report "Test 5: Scoreboard signals";

        for i in 1 to 100 loop
            wait until rising_edge(clk);
            exit when req_ready = '1';
        end loop;
        check(req_ready = '1', "T5: DUT not ready");

        v_offsets := (others => '0');
        v_sb_mask := (others => '0');
        v_sb_mask(7) := '1';

        req_valid   <= '1';
        req_op      <= ISA_LDW;
        req_rd_idx  <= "000111";  -- rd 7
        req_base    <= x"0000000000001000";
        req_size    <= x"0000000000010000";
        req_offsets <= v_offsets;
        req_wdata   <= (others => '0');
        req_exec    <= x"0001";

        -- Wait for sb_set_valid pulse (happens on request acceptance)
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if sb_set_valid = '1' then
                check(sb_set_mask = v_sb_mask,
                      "T5: sb_set_mask mismatch");
                exit;
            end if;
        end loop;
        check(sb_set_valid = '1', "T5: sb_set_valid never asserted");

        req_valid <= '0';

        -- Wait for sb_clr_valid pulse (happens on response/done)
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if sb_clr_valid = '1' then
                check(sb_clr_mask = v_sb_mask,
                      "T5: sb_clr_mask mismatch");
                exit;
            end if;
        end loop;
        check(sb_clr_valid = '1', "T5: sb_clr_valid never asserted");

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 6: DMA read error
        -----------------------------------------------------------------
        report "Test 6: DMA read error";
        for i in 1 to 100 loop wait until rising_edge(clk); exit when req_ready = '1'; end loop;
        check(req_ready = '1', "T6: DUT not ready");

        inject_rd_error <= '1';
        v_offsets := (others => '0');
        req_valid   <= '1';
        req_op      <= ISA_LDW;
        req_rd_idx  <= "000001";
        req_base    <= x"0000000000001000";
        req_size    <= x"0000000000010000";
        req_offsets <= v_offsets;
        req_wdata   <= (others => '0');
        req_exec    <= x"0001";
        wait until rising_edge(clk);
        req_valid <= '0';
        wait_resp("T6: DMA read error");
        check(resp_fault = '1', "T6: expected fault on DMA read error");
        inject_rd_error <= '0';
        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 7: DMA write error
        -----------------------------------------------------------------
        report "Test 7: DMA write error";
        for i in 1 to 100 loop wait until rising_edge(clk); exit when req_ready = '1'; end loop;
        check(req_ready = '1', "T7: DUT not ready");

        inject_wr_error <= '1';
        v_offsets := (others => '0');
        v_wdata   := (others => '0');
        v_wdata(31 downto 0) := x"DEADBEEF";
        req_valid   <= '1';
        req_op      <= ISA_STW;
        req_rd_idx  <= "000000";
        req_base    <= x"0000000000005000";
        req_size    <= x"0000000000010000";
        req_offsets <= v_offsets;
        req_wdata   <= v_wdata;
        req_exec    <= x"0001";
        wait until rising_edge(clk);
        req_valid <= '0';
        wait_resp("T7: DMA write error");
        check(resp_fault = '1', "T7: expected fault on DMA write error");
        inject_wr_error <= '0';
        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL SM_LSU TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
