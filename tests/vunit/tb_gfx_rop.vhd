-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_rop.vhd
-- Standard: VHDL-2008
-- Testbench for ROP: depth functions, alpha blend, write enable

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_rop is
end entity tb_gfx_rop;

architecture sim of tb_gfx_rop is

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal frag_valid   : std_logic := '0';
    signal frag_mask    : std_logic_vector(3 downto 0) := (others => '0');
    signal frag_x       : std_logic_vector(15 downto 0) := (others => '0');
    signal frag_y       : std_logic_vector(15 downto 0) := (others => '0');
    signal frag_color   : std_logic_vector(127 downto 0) := (others => '0');
    signal frag_depth   : std_logic_vector(127 downto 0) := (others => '0');
    signal frag_ready   : std_logic;
    signal db_rd_depth  : std_logic_vector(127 downto 0) := (others => '0');
    signal depth_func   : std_logic_vector(2 downto 0) := (others => '0');
    signal depth_write  : std_logic := '1';
    signal blend_mode   : std_logic_vector(1 downto 0) := (others => '0');
    signal out_valid    : std_logic;
    signal out_mask     : std_logic_vector(3 downto 0);
    signal out_x        : std_logic_vector(15 downto 0);
    signal out_y        : std_logic_vector(15 downto 0);
    signal out_color    : std_logic_vector(127 downto 0);
    signal out_depth    : std_logic_vector(127 downto 0);
    signal out_color_en : std_logic;
    signal out_depth_en : std_logic;

    -- FP32 constants for depth
    constant Z_NEAR : std_logic_vector(31 downto 0) := x"3E800000"; -- 0.25
    constant Z_MID  : std_logic_vector(31 downto 0) := x"3F000000"; -- 0.5
    constant Z_FAR  : std_logic_vector(31 downto 0) := x"3F800000"; -- 1.0

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    function broadcast4(v : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(127 downto 0);
    begin
        for i in 0 to 3 loop
            r(i*32+31 downto i*32) := v;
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

    dut : entity work.gfx_rop
        port map (
            clk          => clk,
            rst          => rst,
            frag_valid   => frag_valid,
            frag_mask    => frag_mask,
            frag_x       => frag_x,
            frag_y       => frag_y,
            frag_color   => frag_color,
            frag_depth   => frag_depth,
            frag_ready   => frag_ready,
            db_rd_depth  => db_rd_depth,
            depth_func   => depth_func,
            depth_write  => depth_write,
            blend_mode   => blend_mode,
            out_valid    => out_valid,
            out_mask     => out_mask,
            out_x        => out_x,
            out_y        => out_y,
            out_color    => out_color,
            out_depth    => out_depth,
            out_color_en => out_color_en,
            out_depth_en => out_depth_en
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: DEPTH_FUNC_ALWAYS - all pixels pass
        -----------------------------------------------------------------
        report "Test 1: Depth ALWAYS";
        depth_func  <= std_logic_vector(to_unsigned(DEPTH_FUNC_ALWAYS, 3));
        depth_write <= '1';
        blend_mode  <= std_logic_vector(to_unsigned(BLEND_DISABLED, 2));
        frag_valid  <= '1';
        frag_mask   <= "1111";
        frag_x      <= x"0000";
        frag_y      <= x"0000";
        frag_color  <= broadcast4(x"FFAABB00");
        frag_depth  <= broadcast4(Z_MID);
        db_rd_depth <= broadcast4(Z_FAR);
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_valid = '1', "ALWAYS out_valid");
        check(out_mask = "1111", "ALWAYS all pixels pass");
        check(out_depth_en = '1', "ALWAYS depth write enabled");

        -----------------------------------------------------------------
        -- Test 2: DEPTH_FUNC_NEVER - all pixels fail
        -----------------------------------------------------------------
        report "Test 2: Depth NEVER";
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_NEVER, 3));
        frag_valid <= '1';
        frag_mask  <= "1111";
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_valid = '1', "NEVER out_valid");
        check(out_mask = "0000", "NEVER all pixels fail");

        -----------------------------------------------------------------
        -- Test 3: DEPTH_FUNC_LESS - 0.25 < 1.0 passes
        -----------------------------------------------------------------
        report "Test 3: Depth LESS (near < far)";
        depth_func  <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        frag_valid  <= '1';
        frag_mask   <= "1111";
        frag_depth  <= broadcast4(Z_NEAR); -- 0.25
        db_rd_depth <= broadcast4(Z_FAR);  -- 1.0
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_mask = "1111", "LESS near<far passes");

        -----------------------------------------------------------------
        -- Test 4: DEPTH_FUNC_LESS - 1.0 < 0.25 fails
        -----------------------------------------------------------------
        report "Test 4: Depth LESS (far < near) fails";
        frag_valid  <= '1';
        frag_depth  <= broadcast4(Z_FAR);  -- 1.0
        db_rd_depth <= broadcast4(Z_NEAR); -- 0.25
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_mask = "0000", "LESS far>near fails");

        -----------------------------------------------------------------
        -- Test 5: DEPTH_FUNC_EQUAL
        -----------------------------------------------------------------
        report "Test 5: Depth EQUAL";
        depth_func  <= std_logic_vector(to_unsigned(DEPTH_FUNC_EQUAL, 3));
        frag_valid  <= '1';
        frag_depth  <= broadcast4(Z_MID);
        db_rd_depth <= broadcast4(Z_MID);
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_mask = "1111", "EQUAL same depth passes");

        -----------------------------------------------------------------
        -- Test 6: Partial mask
        -----------------------------------------------------------------
        report "Test 6: Partial fragment mask";
        depth_func  <= std_logic_vector(to_unsigned(DEPTH_FUNC_ALWAYS, 3));
        frag_valid  <= '1';
        frag_mask   <= "1010"; -- only pixels 1 and 3
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_mask = "1010", "Partial mask preserved");

        -----------------------------------------------------------------
        -- Test 7: Depth write disable
        -----------------------------------------------------------------
        report "Test 7: Depth write disable";
        depth_write <= '0';
        frag_valid  <= '1';
        frag_mask   <= "1111";
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_depth_en = '0', "Depth write disabled");

        -----------------------------------------------------------------
        -- Test 8: Color pass-through (blend disabled)
        -----------------------------------------------------------------
        report "Test 8: Color pass-through";
        depth_write <= '1';
        blend_mode  <= std_logic_vector(to_unsigned(BLEND_DISABLED, 2));
        frag_valid  <= '1';
        frag_color  <= broadcast4(x"AABBCCDD");
        wait until rising_edge(clk);
        frag_valid <= '0';
        wait until rising_edge(clk);
        check(out_color(31 downto 0) = x"AABBCCDD", "Color pass-through pixel 0");

        -----------------------------------------------------------------
        report "=== ALL GFX_ROP TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
