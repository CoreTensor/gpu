-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_quad_shfl.vhd
-- Standard: VHDL-2008
-- Testbench for QUAD_SHFL instruction: lane permutation within 4-lane groups

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;

entity tb_sm_quad_shfl is
end entity tb_sm_quad_shfl;

architecture sim of tb_sm_quad_shfl is

    signal clk        : std_logic := '0';
    signal alu_op     : std_logic_vector(7 downto 0) := (others => '0');
    signal subop      : std_logic_vector(5 downto 0) := (others => '0');
    signal is_imm     : std_logic := '0';
    signal imm12      : std_logic_vector(11 downto 0) := (others => '0');
    signal a_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal b_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal exec_mask  : std_logic_vector(15 downto 0) := (others => '0');
    signal result     : std_logic_vector(511 downto 0);
    signal cmp_result : std_logic_vector(15 downto 0);

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    -- Set each lane to a unique value
    function lane_id_data return std_logic_vector is
        variable r : std_logic_vector(511 downto 0);
    begin
        for i in 0 to 15 loop
            r(i*32+31 downto i*32) := std_logic_vector(to_unsigned(i * 100 + i, 32));
        end loop;
        return r;
    end function;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_alu
        port map (
            clk        => clk,
            rst        => '0',
            alu_op     => alu_op,
            subop      => subop,
            is_imm     => is_imm,
            imm12      => imm12,
            a_data     => a_data,
            b_data     => b_data,
            exec_mask  => exec_mask,
            result     => result,
            cmp_result => cmp_result,
            float_start => '0',
            float_done  => open,
            float_result=> open,
            float_cmp   => open
        );

    stim : process
    begin

        -----------------------------------------------------------------
        -- Test 1: SHFL_X — swap lanes 0<->1, 2<->3 within each quad
        -----------------------------------------------------------------
        report "Test 1: QUAD_SHFL SHFL_X";
        alu_op    <= ISA_QUAD_SHFL;
        subop     <= "000000"; -- mode 0 = SHFL_X
        a_data    <= lane_id_data;
        exec_mask <= x"FFFF";
        wait for 1 ns;

        -- Quad 0: lanes 0,1,2,3 -> should swap 0<->1, 2<->3
        -- Lane 0 gets data from lane 1, lane 1 gets data from lane 0
        check(get_lane(result, 0) = get_lane(lane_id_data, 1),
              "SHFL_X: lane 0 <- lane 1");
        check(get_lane(result, 1) = get_lane(lane_id_data, 0),
              "SHFL_X: lane 1 <- lane 0");
        check(get_lane(result, 2) = get_lane(lane_id_data, 3),
              "SHFL_X: lane 2 <- lane 3");
        check(get_lane(result, 3) = get_lane(lane_id_data, 2),
              "SHFL_X: lane 3 <- lane 2");

        -- Quad 1: lanes 4,5,6,7
        check(get_lane(result, 4) = get_lane(lane_id_data, 5),
              "SHFL_X: lane 4 <- lane 5");
        check(get_lane(result, 5) = get_lane(lane_id_data, 4),
              "SHFL_X: lane 5 <- lane 4");

        -- Quad 3: lanes 12,13,14,15
        check(get_lane(result, 12) = get_lane(lane_id_data, 13),
              "SHFL_X: lane 12 <- lane 13");
        check(get_lane(result, 15) = get_lane(lane_id_data, 14),
              "SHFL_X: lane 15 <- lane 14");

        -----------------------------------------------------------------
        -- Test 2: SHFL_Y — swap lanes 0<->2, 1<->3 within each quad
        -----------------------------------------------------------------
        report "Test 2: QUAD_SHFL SHFL_Y";
        subop <= "000001"; -- mode 1 = SHFL_Y
        wait for 1 ns;

        check(get_lane(result, 0) = get_lane(lane_id_data, 2),
              "SHFL_Y: lane 0 <- lane 2");
        check(get_lane(result, 1) = get_lane(lane_id_data, 3),
              "SHFL_Y: lane 1 <- lane 3");
        check(get_lane(result, 2) = get_lane(lane_id_data, 0),
              "SHFL_Y: lane 2 <- lane 0");
        check(get_lane(result, 3) = get_lane(lane_id_data, 1),
              "SHFL_Y: lane 3 <- lane 1");

        -- Quad 2: lanes 8,9,10,11
        check(get_lane(result, 8) = get_lane(lane_id_data, 10),
              "SHFL_Y: lane 8 <- lane 10");
        check(get_lane(result, 11) = get_lane(lane_id_data, 9),
              "SHFL_Y: lane 11 <- lane 9");

        -----------------------------------------------------------------
        -- Test 3: Exec mask with QUAD_SHFL
        -----------------------------------------------------------------
        report "Test 3: QUAD_SHFL with exec mask";
        subop     <= "000000"; -- SHFL_X
        exec_mask <= x"000F"; -- only quad 0 active
        wait for 1 ns;

        -- Active lanes should shuffle
        check(get_lane(result, 0) = get_lane(lane_id_data, 1),
              "Masked SHFL_X: lane 0 <- lane 1");
        -- Inactive lanes should be zero
        check(get_lane(result, 4) = x"00000000",
              "Masked SHFL_X: lane 4 = 0");

        -----------------------------------------------------------------
        report "=== ALL SM_QUAD_SHFL TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
