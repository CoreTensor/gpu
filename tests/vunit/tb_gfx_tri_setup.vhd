-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tri_setup.vhd
-- Standard: VHDL-2008
-- Testbench for triangle setup: edge equations, bbox, area, backface cull

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_tri_setup is
end entity tb_gfx_tri_setup;

architecture sim of tb_gfx_tri_setup is

    signal clk        : std_logic := '0';
    signal rst        : std_logic := '1';
    signal in_valid   : std_logic := '0';
    signal in_x0, in_y0 : std_logic_vector(31 downto 0) := (others => '0');
    signal in_x1, in_y1 : std_logic_vector(31 downto 0) := (others => '0');
    signal in_x2, in_y2 : std_logic_vector(31 downto 0) := (others => '0');
    signal in_z0, in_z1, in_z2 : std_logic_vector(31 downto 0) := (others => '0');
    signal in_w0, in_w1, in_w2 : std_logic_vector(31 downto 0) := (others => '0');
    signal in_tri_id  : std_logic_vector(15 downto 0) := (others => '0');
    signal in_ready   : std_logic;
    signal out_setup  : tri_setup_t;
    signal out_valid  : std_logic;
    signal out_cull   : std_logic;

    -- Helper: create 16.16 fixed-point from integer
    function to_fp16(val : integer) return std_logic_vector is
    begin
        return std_logic_vector(to_signed(val * 65536, 32));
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
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_tri_setup
        port map (
            clk       => clk,
            rst       => rst,
            in_valid  => in_valid,
            in_x0     => in_x0,
            in_y0     => in_y0,
            in_x1     => in_x1,
            in_y1     => in_y1,
            in_x2     => in_x2,
            in_y2     => in_y2,
            in_z0     => in_z0,
            in_z1     => in_z1,
            in_z2     => in_z2,
            in_w0     => in_w0,
            in_w1     => in_w1,
            in_w2     => in_w2,
            in_tri_id => in_tri_id,
            in_ready  => in_ready,
            out_setup => out_setup,
            out_valid => out_valid,
            out_cull  => out_cull
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Simple CCW triangle (should NOT be culled)
        -- v0=(0,0) v1=(10,0) v2=(0,10) — CCW, area > 0
        -----------------------------------------------------------------
        report "Test 1: CCW triangle (valid)";
        in_valid  <= '1';
        in_x0 <= to_fp16(0);  in_y0 <= to_fp16(0);
        in_x1 <= to_fp16(10); in_y1 <= to_fp16(0);
        in_x2 <= to_fp16(0);  in_y2 <= to_fp16(10);
        in_z0 <= x"3F000000"; -- 0.5
        in_z1 <= x"3F000000";
        in_z2 <= x"3F000000";
        in_w0 <= x"3F800000"; -- 1.0
        in_w1 <= x"3F800000";
        in_w2 <= x"3F800000";
        in_tri_id <= x"0001";
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Wait for output
        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "Test 1 timeout");
        end loop;

        check(out_valid = '1', "T1: out_valid");
        check(out_cull = '0', "T1: CCW should not be culled");
        check(out_setup.tri_id = x"0001", "T1: tri_id preserved");
        -- Bounding box
        check(out_setup.bbox_x0 = x"0000", "T1: bbox_x0 = 0");
        check(out_setup.bbox_y0 = x"0000", "T1: bbox_y0 = 0");

        -----------------------------------------------------------------
        -- Test 2: CW triangle (should be culled - backface)
        -- v0=(0,0) v1=(0,10) v2=(10,0) — CW, area < 0
        -----------------------------------------------------------------
        report "Test 2: CW triangle (backface cull)";
        wait until rising_edge(clk);
        in_valid <= '1';
        in_x0 <= to_fp16(0);  in_y0 <= to_fp16(0);
        in_x1 <= to_fp16(0);  in_y1 <= to_fp16(10);
        in_x2 <= to_fp16(10); in_y2 <= to_fp16(0);
        in_tri_id <= x"0002";
        wait until rising_edge(clk);
        in_valid <= '0';

        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "Test 2 timeout");
        end loop;

        check(out_valid = '1', "T2: out_valid");
        check(out_cull = '1', "T2: CW should be culled");

        -----------------------------------------------------------------
        -- Test 3: Degenerate triangle (collinear vertices)
        -- v0=(0,0) v1=(5,0) v2=(10,0) — all on X axis, area = 0
        -----------------------------------------------------------------
        report "Test 3: Degenerate triangle (collinear)";
        wait until rising_edge(clk);
        in_valid <= '1';
        in_x0 <= to_fp16(0);  in_y0 <= to_fp16(0);
        in_x1 <= to_fp16(5);  in_y1 <= to_fp16(0);
        in_x2 <= to_fp16(10); in_y2 <= to_fp16(0);
        in_tri_id <= x"0003";
        wait until rising_edge(clk);
        in_valid <= '0';

        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "Test 3 timeout");
        end loop;

        check(out_valid = '1', "T3: out_valid");
        check(out_cull = '1', "T3: degenerate should be culled");

        -----------------------------------------------------------------
        -- Test 4: Z and 1/w pass-through
        -----------------------------------------------------------------
        report "Test 4: Z and 1/w values preserved";
        wait until rising_edge(clk);
        in_valid <= '1';
        in_x0 <= to_fp16(0);  in_y0 <= to_fp16(0);
        in_x1 <= to_fp16(8);  in_y1 <= to_fp16(0);
        in_x2 <= to_fp16(0);  in_y2 <= to_fp16(8);
        in_z0 <= x"3E800000"; -- 0.25
        in_z1 <= x"3F000000"; -- 0.5
        in_z2 <= x"3F800000"; -- 1.0
        in_w0 <= x"3F800000"; -- 1.0
        in_w1 <= x"3F000000"; -- 0.5
        in_w2 <= x"3E800000"; -- 0.25
        in_tri_id <= x"0004";
        wait until rising_edge(clk);
        in_valid <= '0';

        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "Test 4 timeout");
        end loop;

        check(out_setup.z0 = x"3E800000", "T4: z0 preserved");
        check(out_setup.z1 = x"3F000000", "T4: z1 preserved");
        check(out_setup.z2 = x"3F800000", "T4: z2 preserved");
        check(out_setup.inv_w0 = x"3F800000", "T4: inv_w0 preserved");
        check(out_setup.inv_w1 = x"3F000000", "T4: inv_w1 preserved");
        check(out_setup.inv_w2 = x"3E800000", "T4: inv_w2 preserved");

        -----------------------------------------------------------------
        report "=== ALL GFX_TRI_SETUP TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
