-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_alu_float.vhd
-- Standard: VHDL-2008
-- Testbench for FP32 float ALU operations: FADD/FSUB/FMUL/FRCP/I2F/F2I/FCMP
-- All float ops are now multi-cycle (via float_start/float_done).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;

entity tb_sm_alu_float is
end entity tb_sm_alu_float;

architecture sim of tb_sm_alu_float is

    constant NUM_LANES : positive := 16;

    signal clk        : std_logic := '0';
    signal rst        : std_logic := '1';

    signal alu_op     : std_logic_vector(7 downto 0)   := (others => '0');
    signal subop      : std_logic_vector(5 downto 0)   := (others => '0');
    signal is_imm     : std_logic                      := '0';
    signal imm12      : std_logic_vector(11 downto 0)  := (others => '0');
    signal a_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal b_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal exec_mask  : std_logic_vector(15 downto 0)  := (others => '0');
    signal result     : std_logic_vector(511 downto 0);
    signal cmp_result : std_logic_vector(15 downto 0);

    signal float_start  : std_logic := '0';
    signal float_done   : std_logic;
    signal float_result : std_logic_vector(511 downto 0);
    signal float_cmp    : std_logic_vector(15 downto 0);

    -- FP32 constants
    constant FP_ZERO     : std_logic_vector(31 downto 0) := x"00000000"; -- 0.0
    constant FP_ONE      : std_logic_vector(31 downto 0) := x"3F800000"; -- 1.0
    constant FP_TWO      : std_logic_vector(31 downto 0) := x"40000000"; -- 2.0
    constant FP_THREE    : std_logic_vector(31 downto 0) := x"40400000"; -- 3.0
    constant FP_FOUR     : std_logic_vector(31 downto 0) := x"40800000"; -- 4.0
    constant FP_HALF     : std_logic_vector(31 downto 0) := x"3F000000"; -- 0.5
    constant FP_NEG_ONE  : std_logic_vector(31 downto 0) := x"BF800000"; -- -1.0
    constant FP_NEG_TWO  : std_logic_vector(31 downto 0) := x"C0000000"; -- -2.0
    constant FP_TEN      : std_logic_vector(31 downto 0) := x"41200000"; -- 10.0
    constant FP_INF_POS  : std_logic_vector(31 downto 0) := x"7F800000"; -- +inf
    constant FP_INF_NEG  : std_logic_vector(31 downto 0) := x"FF800000"; -- -inf
    constant FP_NAN      : std_logic_vector(31 downto 0) := x"7FC00000"; -- quiet NaN
    constant FP_HUNDRED  : std_logic_vector(31 downto 0) := x"42C80000"; -- 100.0
    constant FP_42       : std_logic_vector(31 downto 0) := x"42280000"; -- 42.0

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    function broadcast(val : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(511 downto 0);
    begin
        for i in 0 to 15 loop
            r(i*32+31 downto i*32) := val;
        end loop;
        return r;
    end function;

    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    -- Check if fp32 is NaN
    function is_nan(v : std_logic_vector(31 downto 0)) return boolean is
    begin
        return v(30 downto 23) = "11111111" and v(22 downto 0) /= (22 downto 0 => '0');
    end function;

    -- Check approximate equality: |a-b| <= tolerance ULPs in mantissa
    -- For our FTZ+RTN GPU ALU, we allow 1-2 ULP error
    function fp_approx(a, b : std_logic_vector(31 downto 0);
                       ulp_tol : natural) return boolean is
        variable ai, bi : unsigned(30 downto 0);
        variable diff : integer;
    begin
        if is_nan(a) and is_nan(b) then return true; end if;
        if a(31) /= b(31) then return a = b; end if;
        ai := unsigned(a(30 downto 0));
        bi := unsigned(b(30 downto 0));
        if ai >= bi then
            diff := to_integer(ai - bi);
        else
            diff := to_integer(bi - ai);
        end if;
        return diff <= ulp_tol;
    end function;

begin

    clk <= not clk after 5 ns;

    -- Watchdog: 200us timeout (multi-cycle ops need more time)
    watchdog : process
    begin
        wait for 200 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_alu
        generic map (NUM_LANES => NUM_LANES)
        port map (
            clk         => clk,
            rst         => rst,
            alu_op      => alu_op,
            subop       => subop,
            is_imm      => is_imm,
            imm12       => imm12,
            a_data      => a_data,
            b_data      => b_data,
            exec_mask   => exec_mask,
            result      => result,
            cmp_result  => cmp_result,
            float_start => float_start,
            float_done  => float_done,
            float_result=> float_result,
            float_cmp   => float_cmp
        );

    stim : process
    begin
        -- Release reset
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: FADD -- 1.0 + 2.0 = 3.0
        -----------------------------------------------------------------
        report "Test 1: FADD 1.0 + 2.0 = 3.0";
        alu_op    <= ISA_FADD;
        subop     <= (others => '0');
        is_imm    <= '0';
        a_data    <= broadcast(FP_ONE);
        b_data    <= broadcast(FP_TWO);
        exec_mask <= x"FFFF";
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FADD 1+2 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_THREE,
                  "FADD 1+2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 2: FADD -- identity: x + 0 = x
        -----------------------------------------------------------------
        report "Test 2: FADD identity x + 0 = x";
        a_data <= broadcast(FP_TEN);
        b_data <= broadcast(FP_ZERO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FADD x+0 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TEN,
                  "FADD x+0 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 3: FADD -- negative: 1.0 + (-2.0) = -1.0
        -----------------------------------------------------------------
        report "Test 3: FADD 1.0 + (-2.0) = -1.0";
        a_data <= broadcast(FP_ONE);
        b_data <= broadcast(FP_NEG_TWO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FADD 1+(-2) timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_NEG_ONE,
                  "FADD 1+(-2) lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 4: FADD -- NaN propagation
        -----------------------------------------------------------------
        report "Test 4: FADD NaN propagation";
        a_data <= broadcast(FP_NAN);
        b_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FADD NaN timeout");
        end loop;

        for i in 0 to 15 loop
            check(is_nan(get_lane(float_result, i)),
                  "FADD NaN prop lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 5: FSUB -- 3.0 - 1.0 = 2.0
        -----------------------------------------------------------------
        report "Test 5: FSUB 3.0 - 1.0 = 2.0";
        alu_op <= ISA_FSUB;
        a_data <= broadcast(FP_THREE);
        b_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FSUB 3-1 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TWO,
                  "FSUB 3-1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 6: FSUB -- inf - inf = NaN
        -----------------------------------------------------------------
        report "Test 6: FSUB inf - inf = NaN";
        a_data <= broadcast(FP_INF_POS);
        b_data <= broadcast(FP_INF_POS);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FSUB inf-inf timeout");
        end loop;

        for i in 0 to 15 loop
            check(is_nan(get_lane(float_result, i)),
                  "FSUB inf-inf NaN lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 7: FMUL -- 2.0 * 3.0 = 6.0
        -----------------------------------------------------------------
        report "Test 7: FMUL 2.0 * 3.0 = 6.0";
        alu_op <= ISA_FMUL;
        a_data <= broadcast(FP_TWO);
        b_data <= broadcast(FP_THREE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMUL 2*3 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = x"40C00000", -- 6.0
                  "FMUL 2*3 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 8: FMUL -- 0 * inf = NaN
        -----------------------------------------------------------------
        report "Test 8: FMUL 0 * inf = NaN";
        a_data <= broadcast(FP_ZERO);
        b_data <= broadcast(FP_INF_POS);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMUL 0*inf timeout");
        end loop;

        for i in 0 to 15 loop
            check(is_nan(get_lane(float_result, i)),
                  "FMUL 0*inf NaN lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 9: FMUL -- x * 1.0 = x (identity)
        -----------------------------------------------------------------
        report "Test 9: FMUL identity x * 1.0 = x";
        a_data <= broadcast(FP_TEN);
        b_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMUL x*1 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TEN,
                  "FMUL x*1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 10: FMUL -- sign: (-2) * 3 = -6
        -----------------------------------------------------------------
        report "Test 10: FMUL (-2) * 3 = -6";
        a_data <= broadcast(FP_NEG_TWO);
        b_data <= broadcast(FP_THREE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMUL -2*3 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = x"C0C00000", -- -6.0
                  "FMUL -2*3 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 11: I2F -- convert integer to float
        -----------------------------------------------------------------
        report "Test 11: I2F 42 -> 42.0";
        alu_op <= ISA_I2F;
        a_data <= broadcast(std_logic_vector(to_signed(42, 32)));
        b_data <= (others => '0');
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "I2F 42 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_42,
                  "I2F 42 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 12: I2F -- zero
        -----------------------------------------------------------------
        report "Test 12: I2F 0 -> 0.0";
        a_data <= broadcast(x"00000000");
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "I2F 0 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_ZERO,
                  "I2F 0 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 13: I2F -- negative
        -----------------------------------------------------------------
        report "Test 13: I2F -1 -> -1.0";
        a_data <= broadcast(x"FFFFFFFF"); -- -1
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "I2F -1 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_NEG_ONE,
                  "I2F -1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 14: F2I -- convert float to integer
        -----------------------------------------------------------------
        report "Test 14: F2I 42.0 -> 42";
        alu_op <= ISA_F2I;
        a_data <= broadcast(FP_42);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "F2I 42 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = std_logic_vector(to_signed(42, 32)),
                  "F2I 42 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 15: F2I -- negative
        -----------------------------------------------------------------
        report "Test 15: F2I -1.0 -> -1";
        a_data <= broadcast(FP_NEG_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "F2I -1 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = x"FFFFFFFF",
                  "F2I -1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 16: F2I -- zero
        -----------------------------------------------------------------
        report "Test 16: F2I 0.0 -> 0";
        a_data <= broadcast(FP_ZERO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "F2I 0 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = x"00000000",
                  "F2I 0 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 17: I2F/F2I round-trip
        -----------------------------------------------------------------
        report "Test 17: I2F/F2I round-trip 100";
        alu_op <= ISA_I2F;
        a_data <= broadcast(std_logic_vector(to_signed(100, 32)));
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "I2F 100 timeout");
        end loop;

        -- Now convert back with F2I
        alu_op <= ISA_F2I;
        a_data <= float_result;
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "F2I 100 timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = std_logic_vector(to_signed(100, 32)),
                  "I2F/F2I round-trip 100 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 18: FCMP -- EQ: 1.0 == 1.0
        -----------------------------------------------------------------
        report "Test 18: FCMP EQ 1.0 == 1.0";
        alu_op <= ISA_FCMP;
        subop  <= CMP_EQ;
        a_data <= broadcast(FP_ONE);
        b_data <= broadcast(FP_ONE);
        exec_mask <= x"FFFF";
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FCMP EQ timeout");
        end loop;

        for i in 0 to 15 loop
            check(float_cmp(i) = '1',
                  "FCMP EQ 1==1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 19: FCMP -- LT: 1.0 < 2.0
        -----------------------------------------------------------------
        report "Test 19: FCMP LT 1.0 < 2.0";
        subop  <= CMP_LT;
        a_data <= broadcast(FP_ONE);
        b_data <= broadcast(FP_TWO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FCMP LT timeout");
        end loop;

        for i in 0 to 15 loop
            check(float_cmp(i) = '1',
                  "FCMP LT 1<2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 20: FCMP -- NaN unordered (all comparisons false except NE)
        -----------------------------------------------------------------
        report "Test 20: FCMP NaN unordered";
        subop  <= CMP_EQ;
        a_data <= broadcast(FP_NAN);
        b_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FCMP NaN EQ timeout");
        end loop;

        for i in 0 to 15 loop
            check(float_cmp(i) = '0',
                  "FCMP NaN EQ lane " & integer'image(i));
        end loop;

        -- NaN NE
        subop <= CMP_NE;
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FCMP NaN NE timeout");
        end loop;

        for i in 0 to 15 loop
            check(float_cmp(i) = '1',
                  "FCMP NaN NE lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 21: FCMP -- negative comparison: -2.0 < 1.0
        -----------------------------------------------------------------
        report "Test 21: FCMP LT -2.0 < 1.0";
        subop  <= CMP_LT;
        a_data <= broadcast(FP_NEG_TWO);
        b_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FCMP LT -2<1 timeout");
        end loop;

        for i in 0 to 15 loop
            check(float_cmp(i) = '1',
                  "FCMP LT -2<1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 22: FRCP -- 1/2.0 ~= 0.5 (multi-cycle)
        -----------------------------------------------------------------
        report "Test 22: FRCP 1/2.0 ~= 0.5";
        alu_op <= ISA_FRCP;
        a_data <= broadcast(FP_TWO);
        exec_mask <= x"FFFF";
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FRCP timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_HALF, 4),
                  "FRCP 1/2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 23: FRCP -- 1/1.0 = 1.0
        -----------------------------------------------------------------
        report "Test 23: FRCP 1/1.0 = 1.0";
        a_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FRCP timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_ONE, 4),
                  "FRCP 1/1 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 24: FRCP -- 1/4.0 = 0.25
        -----------------------------------------------------------------
        report "Test 24: FRCP 1/4.0 = 0.25";
        a_data <= broadcast(FP_FOUR);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FRCP timeout");
        end loop;

        for i in 0 to 15 loop
            -- 0.25 = 0x3E800000
            check(fp_approx(get_lane(float_result, i), x"3E800000", 4),
                  "FRCP 1/4 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 25: FMIN basic (min(3.0, 2.0) = 2.0)
        -----------------------------------------------------------------
        report "Test 25: FMIN min(3.0, 2.0) = 2.0";
        alu_op    <= ISA_FMIN;
        subop     <= (others => '0');
        is_imm    <= '0';
        a_data    <= broadcast(FP_THREE);
        b_data    <= broadcast(FP_TWO);
        exec_mask <= x"FFFF";
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMIN timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TWO,
                  "FMIN 3,2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 26: FMIN NaN propagation (min(NaN, 2.0) = 2.0)
        -----------------------------------------------------------------
        report "Test 26: FMIN NaN propagation";
        a_data <= broadcast(FP_NAN);
        b_data <= broadcast(FP_TWO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMIN NaN timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TWO,
                  "FMIN NaN,2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 27: FMAX basic (max(3.0, 2.0) = 3.0)
        -----------------------------------------------------------------
        report "Test 27: FMAX max(3.0, 2.0) = 3.0";
        alu_op <= ISA_FMAX;
        a_data <= broadcast(FP_THREE);
        b_data <= broadcast(FP_TWO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMAX timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_THREE,
                  "FMAX 3,2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 28: FMAX NaN propagation (max(NaN, 2.0) = 2.0)
        -----------------------------------------------------------------
        report "Test 28: FMAX NaN propagation";
        a_data <= broadcast(FP_NAN);
        b_data <= broadcast(FP_TWO);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FMAX NaN timeout");
        end loop;

        for i in 0 to 15 loop
            check(get_lane(float_result, i) = FP_TWO,
                  "FMAX NaN,2 lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 29: FSQRT (sqrt(4.0) ~= 2.0, multi-cycle)
        -----------------------------------------------------------------
        report "Test 29: FSQRT sqrt(4.0) ~= 2.0";
        alu_op    <= ISA_FSQRT;
        a_data    <= broadcast(FP_FOUR);
        exec_mask <= x"FFFF";
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FSQRT timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_TWO, 4),
                  "FSQRT sqrt(4) lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 30: FSQRT (sqrt(1.0) ~= 1.0)
        -----------------------------------------------------------------
        report "Test 30: FSQRT sqrt(1.0) ~= 1.0";
        a_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FSQRT 1.0 timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_ONE, 4),
                  "FSQRT sqrt(1) lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 31: FRSQ (rsqrt(4.0) ~= 0.5)
        -----------------------------------------------------------------
        report "Test 31: FRSQ rsqrt(4.0) ~= 0.5";
        alu_op <= ISA_FRSQ;
        a_data <= broadcast(FP_FOUR);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FRSQ timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_HALF, 4),
                  "FRSQ rsqrt(4) lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 32: FRSQ (rsqrt(1.0) ~= 1.0)
        -----------------------------------------------------------------
        report "Test 32: FRSQ rsqrt(1.0) ~= 1.0";
        a_data <= broadcast(FP_ONE);
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "FRSQ 1.0 timeout");
        end loop;

        for i in 0 to 15 loop
            check(fp_approx(get_lane(float_result, i), FP_ONE, 4),
                  "FRSQ rsqrt(1) lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 33: Exec mask with float ops
        -----------------------------------------------------------------
        report "Test 33: Float exec mask";
        alu_op    <= ISA_FADD;
        a_data    <= broadcast(FP_ONE);
        b_data    <= broadcast(FP_TWO);
        exec_mask <= x"00FF"; -- only lanes 0-7
        wait until rising_edge(clk);

        float_start <= '1';
        wait until rising_edge(clk);
        float_start <= '0';

        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if float_done = '1' then exit; end if;
            check(cyc < 300, "Float mask timeout");
        end loop;

        for i in 0 to 7 loop
            check(get_lane(float_result, i) = FP_THREE,
                  "Float mask active lane " & integer'image(i));
        end loop;
        for i in 8 to 15 loop
            check(get_lane(float_result, i) = x"00000000",
                  "Float mask inactive lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        report "=== ALL SM_ALU_FLOAT TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
