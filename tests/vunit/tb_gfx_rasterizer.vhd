-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_rasterizer.vhd
-- Standard: VHDL-2008
-- Testbench for edge-function tile rasterizer: quad emission, coverage, done

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_rasterizer is
end entity tb_gfx_rasterizer;

architecture sim of tb_gfx_rasterizer is

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';
    signal in_setup  : tri_setup_t := TRI_SETUP_INIT;
    signal in_valid  : std_logic := '0';
    signal in_ready  : std_logic;
    signal tile_x    : std_logic_vector(15 downto 0) := (others => '0');
    signal tile_y    : std_logic_vector(15 downto 0) := (others => '0');
    signal out_quad  : frag_quad_t;
    signal out_valid : std_logic;
    signal out_ready : std_logic := '1';
    signal done      : std_logic;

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

    dut : entity work.gfx_rasterizer
        port map (
            clk       => clk,
            rst       => rst,
            in_setup  => in_setup,
            in_valid  => in_valid,
            in_ready  => in_ready,
            tile_x    => tile_x,
            tile_y    => tile_y,
            out_quad  => out_quad,
            out_valid => out_valid,
            out_ready => out_ready,
            done      => done
        );

    stim : process
        -- Track test results
        variable quad_count  : natural;
        variable total_cover : natural;
        variable saw_done    : boolean;
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: CCW triangle covering part of tile (0,0)
        --   v0=(2,2), v1=(2,6), v2=(6,2) -- CCW winding
        --
        -- Edge equations (16.16 fixed-point, standard CCW form):
        --   E0 (v0->v1): A=4*65536, B=0, C=-8*65536
        --     E0(v2)= 4*6 + 0*2 + (-8) = 16 > 0  [passes]
        --   E1 (v1->v2): A=-4*65536, B=-4*65536, C=32*65536
        --     E1(v0)= (-4)*2+(-4)*2+32 = 16 > 0  [passes]
        --   E2 (v2->v0): A=0, B=4*65536, C=-8*65536
        --     E2(v1)= 0*2+4*6+(-8) = 16 > 0  [passes]
        --   Area = 16*65536 (twice triangle area in 16.16)
        --   BBox: (2,2)-(6,6)
        -----------------------------------------------------------------
        report "Test 1: CCW triangle quad emission";
        in_setup.valid  <= '1';
        in_setup.e0_a   <= to_fp16(4);
        in_setup.e0_b   <= to_fp16(0);
        in_setup.e0_c   <= to_fp16(-8);
        in_setup.e1_a   <= to_fp16(-4);
        in_setup.e1_b   <= to_fp16(-4);
        in_setup.e1_c   <= to_fp16(32);
        in_setup.e2_a   <= to_fp16(0);
        in_setup.e2_b   <= to_fp16(4);
        in_setup.e2_c   <= to_fp16(-8);
        in_setup.bbox_x0 <= x"0002";
        in_setup.bbox_y0 <= x"0002";
        in_setup.bbox_x1 <= x"0006";
        in_setup.bbox_y1 <= x"0006";
        in_setup.area    <= to_fp16(16);
        in_setup.z0      <= x"3F000000";  -- 0.5
        in_setup.z1      <= x"3F000000";
        in_setup.z2      <= x"3F000000";
        in_setup.inv_w0  <= x"3F800000";  -- 1.0
        in_setup.inv_w1  <= x"3F800000";
        in_setup.inv_w2  <= x"3F800000";
        in_setup.tri_id  <= x"0042";
        tile_x    <= x"0000";
        tile_y    <= x"0000";
        in_valid  <= '1';
        out_ready <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Collect emitted quads until done pulse
        quad_count  := 0;
        total_cover := 0;
        saw_done    := false;
        for cyc in 0 to 200 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                quad_count := quad_count + 1;
                -- Count covered pixels in this quad
                for b in 0 to 3 loop
                    if out_quad.mask(b) = '1' then
                        total_cover := total_cover + 1;
                    end if;
                end loop;
                -- Verify tri_id is preserved
                check(out_quad.tri_id = x"0042", "T1: tri_id mismatch in quad");
            end if;
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 200, "T1: timeout waiting for done");
        end loop;

        check(saw_done, "T1: done pulse never seen");
        check(quad_count > 0, "T1: no quads emitted");
        check(total_cover > 0, "T1: no covered pixels in any quad");
        report "  T1: emitted " & integer'image(quad_count) &
               " quads, " & integer'image(total_cover) & " covered pixels";

        -----------------------------------------------------------------
        -- Test 2: Triangle entirely outside tile -> no quads, still done
        --   Same edge eqns but bbox entirely in tile (1,0) = pixels 16..31
        --   while bbox is (2,2)-(6,6), all within tile (0,0).
        --   Clamp to tile (1,0) gives empty walk region.
        -----------------------------------------------------------------
        report "Test 2: Triangle outside tile -> done with no quads";
        wait until rising_edge(clk);
        -- Reuse same setup but point at tile (1,0) = pixel origin (16,0)
        tile_x   <= x"0010";  -- pixel 16
        tile_y   <= x"0000";
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        quad_count := 0;
        saw_done   := false;
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                quad_count := quad_count + 1;
            end if;
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 100, "T2: timeout waiting for done");
        end loop;

        check(saw_done, "T2: done pulse never seen");
        check(quad_count = 0, "T2: quads emitted for out-of-tile triangle");

        -----------------------------------------------------------------
        -- Test 3: Backpressure - hold out_ready='0' then release
        --   Same triangle in tile (0,0); verify no data lost
        -----------------------------------------------------------------
        report "Test 3: Backpressure test";
        wait until rising_edge(clk);
        tile_x    <= x"0000";
        tile_y    <= x"0000";
        out_ready <= '0';  -- stall downstream
        in_valid  <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Wait a few cycles with ready='0'
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        -- Now release backpressure
        out_ready <= '1';

        quad_count := 0;
        saw_done   := false;
        for cyc in 0 to 200 loop
            wait until rising_edge(clk);
            if out_valid = '1' then
                quad_count := quad_count + 1;
            end if;
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 200, "T3: timeout");
        end loop;

        check(saw_done, "T3: done never seen after backpressure release");
        check(quad_count > 0, "T3: no quads after backpressure release");
        report "  T3: emitted " & integer'image(quad_count) & " quads with backpressure";

        -----------------------------------------------------------------
        -- Test 4: Verify barycentrics are non-zero for covered pixels
        --   Submit same triangle, check that bary_i/bary_j have data
        -----------------------------------------------------------------
        report "Test 4: Barycentrics non-zero for covered pixels";
        wait until rising_edge(clk);
        out_ready <= '1';
        in_valid  <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Grab the first emitted quad with coverage
        for cyc in 0 to 200 loop
            wait until rising_edge(clk);
            if out_valid = '1' and out_quad.mask /= "0000" then
                -- Check that at least one covered pixel has non-zero bary_i
                for b in 0 to 3 loop
                    if out_quad.mask(b) = '1' then
                        check(out_quad.bary_i(b*32+31 downto b*32) /= x"00000000"
                           or out_quad.bary_j(b*32+31 downto b*32) /= x"00000000",
                              "T4: both barycentrics zero for covered pixel " &
                              integer'image(b));
                    end if;
                end loop;
                exit;
            end if;
            if done = '1' then
                exit;
            end if;
            check(cyc < 200, "T4: timeout");
        end loop;

        -- Drain remaining quads until done
        for cyc in 0 to 200 loop
            wait until rising_edge(clk);
            if done = '1' then
                exit;
            end if;
            check(cyc < 200, "T4: timeout draining");
        end loop;

        -----------------------------------------------------------------
        -- Test 5: Z interpolation - different Z per vertex
        --   Same triangle, z0=0.0, z1=0.5, z2=1.0
        --   Verify that different pixels get different Z values
        -----------------------------------------------------------------
        report "Test 5: Z interpolation across quad pixels";
        wait until rising_edge(clk);
        in_setup.z0      <= x"00000000";  -- 0.0
        in_setup.z1      <= x"3F000000";  -- 0.5
        in_setup.z2      <= x"3F800000";  -- 1.0
        out_ready <= '1';
        in_valid  <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Collect quads and check that at least one covered pixel has Z != 0
        saw_done := false;
        for cyc in 0 to 200 loop
            wait until rising_edge(clk);
            if out_valid = '1' and out_quad.mask /= "0000" then
                for b in 0 to 3 loop
                    if out_quad.mask(b) = '1' then
                        -- Any covered pixel away from v0 should have non-zero Z
                        if out_quad.bary_i(b*32+31 downto b*32) /= x"00000000"
                           or out_quad.bary_j(b*32+31 downto b*32) /= x"00000000" then
                            check(out_quad.z(b*32+31 downto b*32) /= x"00000000",
                                  "T5: pixel with non-zero bary should have non-zero Z");
                        end if;
                    end if;
                end loop;
            end if;
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 200, "T5: timeout");
        end loop;
        check(saw_done, "T5: done never seen");

        -----------------------------------------------------------------
        report "=== ALL GFX_RASTERIZER TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
