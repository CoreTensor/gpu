-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_predicate.vhd
-- Standard: VHDL-2008
-- Testbench for sm_predicate: predicate write/read, exec mask, predicate ALU,
-- PBRA divergence, and SREG logic.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_predicate is
end entity tb_sm_predicate;

architecture sim of tb_sm_predicate is

    constant NUM_LANES : positive := 16;
    constant NUM_WAVES : positive := 16;
    constant NUM_PREDS : positive := 4;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Predicate read
    signal rd_wave     : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_pred_idx : std_logic_vector(1 downto 0) := (others => '0');
    signal rd_pred     : std_logic_vector(NUM_LANES-1 downto 0);

    -- Predicate write
    signal wr_valid    : std_logic := '0';
    signal wr_wave     : std_logic_vector(3 downto 0) := (others => '0');
    signal wr_pred_idx : std_logic_vector(1 downto 0) := (others => '0');
    signal wr_data     : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal wr_exec     : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

    -- Predicate ALU
    signal palu_valid  : std_logic := '0';
    signal palu_wave   : std_logic_vector(3 downto 0) := (others => '0');
    signal palu_op     : std_logic_vector(7 downto 0) := (others => '0');
    signal palu_pd     : std_logic_vector(1 downto 0) := (others => '0');
    signal palu_pa     : std_logic_vector(1 downto 0) := (others => '0');
    signal palu_pb     : std_logic_vector(1 downto 0) := (others => '0');

    -- PBRA
    signal pbra_valid     : std_logic := '0';
    signal pbra_wave      : std_logic_vector(3 downto 0) := (others => '0');
    signal pbra_pred      : std_logic_vector(1 downto 0) := (others => '0');
    signal pbra_exec      : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal pbra_taken     : std_logic_vector(NUM_LANES-1 downto 0);
    signal pbra_fall      : std_logic_vector(NUM_LANES-1 downto 0);
    signal pbra_all_taken : std_logic;
    signal pbra_all_fall  : std_logic;

    -- SREG
    signal sreg_valid     : std_logic := '0';
    signal sreg_idx       : std_logic_vector(5 downto 0) := (others => '0');
    signal sreg_wg_id_x   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_wg_id_y   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_wg_id_z   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_group_x   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_group_y   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_group_z   : std_logic_vector(15 downto 0) := (others => '0');
    signal sreg_desc_root  : std_logic_vector(31 downto 0) := (others => '0');
    signal sreg_param_lo   : std_logic_vector(31 downto 0) := (others => '0');
    signal sreg_param_hi   : std_logic_vector(31 downto 0) := (others => '0');
    signal sreg_data       : std_logic_vector(NUM_LANES*32-1 downto 0);

    ---------------------------------------------------------------------------
    -- Helper
    ---------------------------------------------------------------------------
    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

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

    dut : entity work.sm_predicate
        generic map (
            NUM_LANES => NUM_LANES,
            NUM_WAVES => NUM_WAVES,
            NUM_PREDS => NUM_PREDS
        )
        port map (
            clk            => clk,
            rst            => rst,
            rd_wave        => rd_wave,
            rd_pred_idx    => rd_pred_idx,
            rd_pred        => rd_pred,
            wr_valid       => wr_valid,
            wr_wave        => wr_wave,
            wr_pred_idx    => wr_pred_idx,
            wr_data        => wr_data,
            wr_exec        => wr_exec,
            palu_valid     => palu_valid,
            palu_wave      => palu_wave,
            palu_op        => palu_op,
            palu_pd        => palu_pd,
            palu_pa        => palu_pa,
            palu_pb        => palu_pb,
            pbra_valid     => pbra_valid,
            pbra_wave      => pbra_wave,
            pbra_pred      => pbra_pred,
            pbra_exec      => pbra_exec,
            pbra_taken     => pbra_taken,
            pbra_fall      => pbra_fall,
            pbra_all_taken => pbra_all_taken,
            pbra_all_fall  => pbra_all_fall,
            sreg_valid     => sreg_valid,
            sreg_idx       => sreg_idx,
            sreg_wg_id_x  => sreg_wg_id_x,
            sreg_wg_id_y  => sreg_wg_id_y,
            sreg_wg_id_z  => sreg_wg_id_z,
            sreg_group_x   => sreg_group_x,
            sreg_group_y   => sreg_group_y,
            sreg_group_z   => sreg_group_z,
            sreg_desc_root => sreg_desc_root,
            sreg_param_lo  => sreg_param_lo,
            sreg_param_hi  => sreg_param_hi,
            sreg_data      => sreg_data
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Write and read predicate
        -----------------------------------------------------------------
        report "Test 1: Write and read predicate";

        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "00";  -- p0
        wr_data     <= x"FF00";
        wr_exec     <= x"FFFF";  -- all lanes
        wait until rising_edge(clk);
        wr_valid <= '0';

        -- Wait 1 cycle for clocked write
        wait_cycles(1);

        -- Combinational read
        rd_wave     <= x"0";
        rd_pred_idx <= "00";
        wait for 1 ns;  -- small delta for combinational settle

        check(rd_pred = x"FF00", "T1: p0 = 0xFF00");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Partial exec mask write
        -----------------------------------------------------------------
        report "Test 2: Partial exec mask write";

        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "01";  -- p1
        wr_data     <= x"FFFF";
        wr_exec     <= x"00FF";  -- only lanes 0-7
        wait until rising_edge(clk);
        wr_valid <= '0';

        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "01";
        wait for 1 ns;

        -- Bits 0-7 should be '1', bits 8-15 should be '0'
        check(rd_pred(7 downto 0) = x"FF",
              "T2: p1 bits 7:0 = 0xFF (written)");
        check(rd_pred(15 downto 8) = x"00",
              "T2: p1 bits 15:8 = 0x00 (not written, exec mask=0)");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: PAND
        -----------------------------------------------------------------
        report "Test 3: PAND";

        -- p0 = x"FF00" (from Test 1), p1 = x"00FF" (from Test 2)
        -- Actually re-write p1 = x"0FF0" for this test
        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "01";  -- p1
        wr_data     <= x"0FF0";
        wr_exec     <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- PAND: pd=2, pa=0, pb=1 => p2 = p0 AND p1 = x"FF00" AND x"0FF0" = x"0F00"
        palu_valid <= '1';
        palu_wave  <= x"0";
        palu_op    <= ISA_PAND;
        palu_pd    <= "10";  -- p2
        palu_pa    <= "00";  -- p0
        palu_pb    <= "01";  -- p1
        wait until rising_edge(clk);
        palu_valid <= '0';
        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "10";  -- p2
        wait for 1 ns;

        check(rd_pred = x"0F00", "T3: PAND p2 = 0x0F00");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: POR
        -----------------------------------------------------------------
        report "Test 4: POR";

        -- POR: pd=3, pa=0, pb=1 => p3 = p0 OR p1 = x"FF00" OR x"0FF0" = x"FFF0"
        palu_valid <= '1';
        palu_wave  <= x"0";
        palu_op    <= ISA_POR;
        palu_pd    <= "11";  -- p3
        palu_pa    <= "00";  -- p0
        palu_pb    <= "01";  -- p1
        wait until rising_edge(clk);
        palu_valid <= '0';
        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "11";  -- p3
        wait for 1 ns;

        check(rd_pred = x"FFF0", "T4: POR p3 = 0xFFF0");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: PXOR
        -----------------------------------------------------------------
        report "Test 5: PXOR";

        -- PXOR: pd=2, pa=0, pb=1 => p2 = p0 XOR p1 = x"FF00" XOR x"0FF0" = x"F0F0"
        palu_valid <= '1';
        palu_wave  <= x"0";
        palu_op    <= ISA_PXOR;
        palu_pd    <= "10";  -- p2
        palu_pa    <= "00";  -- p0
        palu_pb    <= "01";  -- p1
        wait until rising_edge(clk);
        palu_valid <= '0';
        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "10";  -- p2
        wait for 1 ns;

        check(rd_pred = x"F0F0", "T5: PXOR p2 = 0xF0F0");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: PNOT
        -----------------------------------------------------------------
        report "Test 6: PNOT";

        -- PNOT: pd=3, pa=0 => p3 = NOT p0 = NOT x"FF00" = x"00FF"
        palu_valid <= '1';
        palu_wave  <= x"0";
        palu_op    <= ISA_PNOT;
        palu_pd    <= "11";  -- p3
        palu_pa    <= "00";  -- p0
        palu_pb    <= "00";  -- don't care
        wait until rising_edge(clk);
        palu_valid <= '0';
        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "11";  -- p3
        wait for 1 ns;

        check(rd_pred = x"00FF", "T6: PNOT p3 = 0x00FF");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: PMOV
        -----------------------------------------------------------------
        report "Test 7: PMOV";

        -- PMOV: pd=2, pa=1 => p2 = p1 = x"0FF0"
        palu_valid <= '1';
        palu_wave  <= x"0";
        palu_op    <= ISA_PMOV;
        palu_pd    <= "10";  -- p2
        palu_pa    <= "01";  -- p1
        palu_pb    <= "00";  -- don't care
        wait until rising_edge(clk);
        palu_valid <= '0';
        wait_cycles(1);

        rd_wave     <= x"0";
        rd_pred_idx <= "10";  -- p2
        wait for 1 ns;

        check(rd_pred = x"0FF0", "T7: PMOV p2 = 0x0FF0");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: PBRA - all taken
        -----------------------------------------------------------------
        report "Test 8: PBRA - all taken";

        -- Write p0 = x"FFFF" for wave 0
        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "00";
        wr_data     <= x"FFFF";
        wr_exec     <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- PBRA: combinational
        pbra_valid <= '1';
        pbra_wave  <= x"0";
        pbra_pred  <= "00";
        pbra_exec  <= x"FFFF";
        wait for 1 ns;

        check(pbra_taken = x"FFFF", "T8: pbra_taken = 0xFFFF");
        check(pbra_fall = x"0000", "T8: pbra_fall = 0x0000");
        check(pbra_all_taken = '1', "T8: pbra_all_taken = 1");
        check(pbra_all_fall = '0', "T8: pbra_all_fall = 0");

        pbra_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 9: PBRA - all fall
        -----------------------------------------------------------------
        report "Test 9: PBRA - all fall";

        -- Write p0 = x"0000" for wave 0
        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "00";
        wr_data     <= x"0000";
        wr_exec     <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        pbra_valid <= '1';
        pbra_wave  <= x"0";
        pbra_pred  <= "00";
        pbra_exec  <= x"FFFF";
        wait for 1 ns;

        check(pbra_taken = x"0000", "T9: pbra_taken = 0x0000");
        check(pbra_fall = x"FFFF", "T9: pbra_fall = 0xFFFF");
        check(pbra_all_taken = '0', "T9: pbra_all_taken = 0");
        check(pbra_all_fall = '1', "T9: pbra_all_fall = 1");

        pbra_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 10: PBRA - divergent
        -----------------------------------------------------------------
        report "Test 10: PBRA - divergent";

        -- Write p0 = x"00FF" for wave 0
        wr_valid    <= '1';
        wr_wave     <= x"0";
        wr_pred_idx <= "00";
        wr_data     <= x"00FF";
        wr_exec     <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        pbra_valid <= '1';
        pbra_wave  <= x"0";
        pbra_pred  <= "00";
        pbra_exec  <= x"FFFF";
        wait for 1 ns;

        check(pbra_taken = x"00FF", "T10: pbra_taken = 0x00FF");
        check(pbra_fall = x"FF00", "T10: pbra_fall = 0xFF00");
        check(pbra_all_taken = '0', "T10: pbra_all_taken = 0");
        check(pbra_all_fall = '0', "T10: pbra_all_fall = 0");

        pbra_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 11: SREG lane_id
        -----------------------------------------------------------------
        report "Test 11: SREG lane_id";

        sreg_valid <= '1';
        sreg_idx   <= "000000";  -- SREG_LANE_ID = 0
        wait for 1 ns;

        for i in 0 to NUM_LANES-1 loop
            check(get_lane(sreg_data, i) =
                  std_logic_vector(to_unsigned(i, 32)),
                  "T11: lane " & integer'image(i) & " = " & integer'image(i));
        end loop;

        sreg_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 12: SREG group_x
        -----------------------------------------------------------------
        report "Test 12: SREG group_x";

        sreg_valid   <= '1';
        sreg_wg_id_x <= x"0005";
        sreg_idx     <= "000100";  -- SREG_GROUP_X = 4
        wait for 1 ns;

        for i in 0 to NUM_LANES-1 loop
            check(get_lane(sreg_data, i) = x"00000005",
                  "T12: lane " & integer'image(i) & " = 5");
        end loop;

        sreg_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 13: SREG desc_root
        -----------------------------------------------------------------
        report "Test 13: SREG desc_root";

        sreg_valid     <= '1';
        sreg_desc_root <= x"12345678";
        sreg_idx       <= "001010";  -- SREG_DESC_ROOT = 10
        wait for 1 ns;

        for i in 0 to NUM_LANES-1 loop
            check(get_lane(sreg_data, i) = x"12345678",
                  "T13: lane " & integer'image(i) & " = 0x12345678");
        end loop;

        sreg_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 14: SREG param_lo / param_hi
        -----------------------------------------------------------------
        report "Test 14: SREG param_lo / param_hi";

        sreg_valid    <= '1';
        sreg_param_lo <= x"AABBCCDD";
        sreg_param_hi <= x"11223344";

        -- Check PARAM_LO
        sreg_idx <= "001011";  -- SREG_PARAM_LO = 11
        wait for 1 ns;

        for i in 0 to NUM_LANES-1 loop
            check(get_lane(sreg_data, i) = x"AABBCCDD",
                  "T14a: param_lo lane " & integer'image(i) & " = 0xAABBCCDD");
        end loop;

        -- Check PARAM_HI
        sreg_idx <= "001100";  -- SREG_PARAM_HI = 12
        wait for 1 ns;

        for i in 0 to NUM_LANES-1 loop
            check(get_lane(sreg_data, i) = x"11223344",
                  "T14b: param_hi lane " & integer'image(i) & " = 0x11223344");
        end loop;

        sreg_valid <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL SM_PREDICATE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
