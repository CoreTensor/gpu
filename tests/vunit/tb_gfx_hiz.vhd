-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_hiz.vhd
-- Standard: VHDL-2008
-- Testbench for Hi-Z coarse depth test: pass/reject, clear, depth functions

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_hiz is
end entity tb_gfx_hiz;

architecture sim of tb_gfx_hiz is

    signal clk        : std_logic := '0';
    signal rst        : std_logic := '1';
    signal in_quad    : frag_quad_t := FRAG_QUAD_INIT;
    signal in_valid   : std_logic := '0';
    signal pass       : std_logic;
    signal clear      : std_logic := '0';
    signal depth_func : std_logic_vector(2 downto 0) := (others => '0');

    -- Float32 constants
    constant F32_0p0  : std_logic_vector(31 downto 0) := x"00000000"; -- 0.0
    constant F32_0p25 : std_logic_vector(31 downto 0) := x"3E800000"; -- 0.25
    constant F32_0p5  : std_logic_vector(31 downto 0) := x"3F000000"; -- 0.5
    constant F32_0p75 : std_logic_vector(31 downto 0) := x"3F400000"; -- 0.75
    constant F32_0p9  : std_logic_vector(31 downto 0) := x"3F666666"; -- ~0.9
    constant F32_1p0  : std_logic_vector(31 downto 0) := x"3F800000"; -- 1.0

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Build a frag_quad with uniform Z across all 4 pixels, at position (qx,qy)
    function make_quad(z_val : std_logic_vector(31 downto 0);
                       qx, qy : natural)
        return frag_quad_t is
        variable q : frag_quad_t;
    begin
        q.valid  := '1';
        q.mask   := "1111";
        q.x      := std_logic_vector(to_unsigned(qx, 16));
        q.y      := std_logic_vector(to_unsigned(qy, 16));
        q.tri_id := x"0001";
        q.bary_i := (others => '0');
        q.bary_j := (others => '0');
        for i in 0 to 3 loop
            q.z(i*32+31 downto i*32) := z_val;
        end loop;
        return q;
    end function;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_hiz
        port map (
            clk        => clk,
            rst        => rst,
            in_quad    => in_quad,
            in_valid   => in_valid,
            pass       => pass,
            clear      => clear,
            depth_func => depth_func
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: DEPTH_FUNC_LESS, Z=0.5 vs initial max=1.0 -> pass
        -- Block initial state: min=0.0, max=1.0.
        -- Quad Z=0.5, so quad_zmin=0.5 < block_max=1.0 -> pass.
        -----------------------------------------------------------------
        report "Test 1: LESS, Z=0.5 vs max=1.0 -> pass";
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        in_quad    <= make_quad(F32_0p5, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        -- Result appears one cycle after input (registered output)
        wait until rising_edge(clk);
        check(pass = '1', "T1: Z=0.5 should pass LESS vs max=1.0");

        -----------------------------------------------------------------
        -- Test 2: DEPTH_FUNC_LESS, Z=0.9 in same block -> should pass
        -- After T1, block max was updated to max(1.0, 0.5)=1.0
        -- (and min updated to min(0.0, 0.5) = 0.0).
        -- So Z=0.9 < 1.0 -> pass.
        -----------------------------------------------------------------
        report "Test 2: LESS, Z=0.9 vs max=1.0 -> pass";
        wait until rising_edge(clk);
        in_quad  <= make_quad(F32_0p9, 0, 0);
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T2: Z=0.9 should pass LESS vs max=1.0");

        -----------------------------------------------------------------
        -- Test 3: DEPTH_FUNC_NEVER -> always reject
        -----------------------------------------------------------------
        report "Test 3: NEVER -> reject";
        wait until rising_edge(clk);
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_NEVER, 3));
        in_quad    <= make_quad(F32_0p5, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '0', "T3: NEVER should reject");

        -----------------------------------------------------------------
        -- Test 4: DEPTH_FUNC_ALWAYS -> always pass
        -----------------------------------------------------------------
        report "Test 4: ALWAYS -> pass";
        wait until rising_edge(clk);
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_ALWAYS, 3));
        in_quad    <= make_quad(F32_1p0, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T4: ALWAYS should pass");

        -----------------------------------------------------------------
        -- Test 5: Clear resets blocks, then test LESS with Z=0.25
        -- After clear, block max=1.0 (reset value).
        -- Z=0.25 < 1.0 -> pass.
        -----------------------------------------------------------------
        report "Test 5: Clear then LESS Z=0.25 -> pass";
        wait until rising_edge(clk);
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        -- Wait for clear FSM to finish (16 blocks, 1 per cycle)
        for cyc in 0 to 25 loop
            wait until rising_edge(clk);
        end loop;

        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        in_quad    <= make_quad(F32_0p25, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T5: Z=0.25 should pass LESS after clear");

        -----------------------------------------------------------------
        -- Test 6: GREATER, Z=0.75 vs block min=0.0 -> pass
        -- After clear, min=0.0. quad_zmax=0.75 > block_min=0.0 -> pass.
        -----------------------------------------------------------------
        report "Test 6: GREATER Z=0.75 vs min=0.0 -> pass";
        wait until rising_edge(clk);
        -- Clear first to reset
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 25 loop
            wait until rising_edge(clk);
        end loop;

        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_GREATER, 3));
        in_quad    <= make_quad(F32_0p75, 4, 4);  -- different block (1,1)
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T6: GREATER Z=0.75 > min=0.0 should pass");

        -----------------------------------------------------------------
        -- Test 7: Different block (0,0) vs (4,4) are independent
        -- Submit to block at (0,0) with LESS and a large Z; after T5
        -- updated block (0,0) min/max. Clear resets all. Verify block
        -- at quad (8,8) = block (2,2) still has clean state.
        -----------------------------------------------------------------
        report "Test 7: Block independence after clear";
        wait until rising_edge(clk);
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 25 loop
            wait until rising_edge(clk);
        end loop;

        -- Write to block (0,0) with Z=0.5
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        in_quad    <= make_quad(F32_0p5, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T7a: block(0,0) LESS Z=0.5 pass");

        -- Now test block (2,2) at pixel (8,8) - should still have max=1.0
        wait until rising_edge(clk);
        in_quad  <= make_quad(F32_0p9, 8, 8);
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T7b: block(2,2) untouched, LESS Z=0.9 pass");

        -----------------------------------------------------------------
        -- Test 8: Partial mask - only some pixels valid
        -----------------------------------------------------------------
        report "Test 8: Partial mask quad";
        wait until rising_edge(clk);
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 25 loop
            wait until rising_edge(clk);
        end loop;

        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        in_quad        <= make_quad(F32_0p5, 0, 0);
        -- Override: only pixel 0 and 2 valid
        in_quad.mask   <= "0101";
        -- Set pixels 1 and 3 Z to 0 (masked out, should be ignored)
        in_quad.z(63 downto 32)  <= F32_0p0;
        in_quad.z(127 downto 96) <= F32_0p0;
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T8: partial mask quad should pass LESS");

        -----------------------------------------------------------------
        -- Test 9: All-masked quad (mask="0000") -> pass, block unchanged
        -----------------------------------------------------------------
        report "Test 9: All-masked quad -> conservative pass";
        wait until rising_edge(clk);
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 25 loop
            wait until rising_edge(clk);
        end loop;

        -- Submit a quad with Z=0.5 to block (0,0) to set known min/max
        depth_func <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        in_quad    <= make_quad(F32_0p5, 0, 0);
        in_valid   <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T9a: setup quad should pass");

        -- Now submit all-masked quad to same block
        wait until rising_edge(clk);
        in_quad      <= make_quad(F32_0p0, 0, 0);
        in_quad.mask <= "0000";
        in_valid     <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T9b: all-masked quad should pass conservatively");

        -- Verify block state not corrupted: Z=0.25 should still pass LESS
        -- (block max was updated to max(1.0, 0.5)=1.0 from T9a)
        wait until rising_edge(clk);
        in_quad  <= make_quad(F32_0p25, 0, 0);
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        wait until rising_edge(clk);
        check(pass = '1', "T9c: block not corrupted, Z=0.25 should pass");

        -----------------------------------------------------------------
        report "=== ALL GFX_HIZ TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
