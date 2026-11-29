-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_pipeline.vhd
-- Standard: VHDL-2008
-- Integration test: triangle setup -> rasterizer -> ROP pipeline connectivity.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_pipeline is
end entity tb_gfx_pipeline;

architecture sim of tb_gfx_pipeline is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- tri_setup ports
    signal ts_in_valid  : std_logic := '0';
    signal ts_in_x0, ts_in_y0 : std_logic_vector(31 downto 0) := (others => '0');
    signal ts_in_x1, ts_in_y1 : std_logic_vector(31 downto 0) := (others => '0');
    signal ts_in_x2, ts_in_y2 : std_logic_vector(31 downto 0) := (others => '0');
    signal ts_in_z0, ts_in_z1, ts_in_z2 : std_logic_vector(31 downto 0) := (others => '0');
    signal ts_in_w0, ts_in_w1, ts_in_w2 : std_logic_vector(31 downto 0) := (others => '0');
    signal ts_in_tri_id : std_logic_vector(15 downto 0) := (others => '0');
    signal ts_in_ready  : std_logic;
    signal ts_out_setup : tri_setup_t;
    signal ts_out_valid : std_logic;
    signal ts_out_cull  : std_logic;

    -- rasterizer ports
    signal rast_in_valid  : std_logic := '0';
    signal rast_in_ready  : std_logic;
    signal rast_tile_x    : std_logic_vector(15 downto 0) := (others => '0');
    signal rast_tile_y    : std_logic_vector(15 downto 0) := (others => '0');
    signal rast_out_quad  : frag_quad_t;
    signal rast_out_valid : std_logic;
    signal rast_out_ready : std_logic := '1';
    signal rast_done      : std_logic;

    -- ROP ports
    signal rop_frag_valid   : std_logic := '0';
    signal rop_frag_mask    : std_logic_vector(3 downto 0) := (others => '0');
    signal rop_frag_x       : std_logic_vector(15 downto 0) := (others => '0');
    signal rop_frag_y       : std_logic_vector(15 downto 0) := (others => '0');
    signal rop_frag_color   : std_logic_vector(127 downto 0) := (others => '0');
    signal rop_frag_depth   : std_logic_vector(127 downto 0) := (others => '0');
    signal rop_frag_ready   : std_logic;
    signal rop_db_rd_depth  : std_logic_vector(127 downto 0) := (others => '0');
    signal rop_depth_func   : std_logic_vector(2 downto 0) := (others => '0');
    signal rop_depth_write  : std_logic := '1';
    signal rop_blend_mode   : std_logic_vector(1 downto 0) := (others => '0');
    signal rop_out_valid    : std_logic;
    signal rop_out_mask     : std_logic_vector(3 downto 0);
    signal rop_out_x        : std_logic_vector(15 downto 0);
    signal rop_out_y        : std_logic_vector(15 downto 0);
    signal rop_out_color    : std_logic_vector(127 downto 0);
    signal rop_out_depth    : std_logic_vector(127 downto 0);
    signal rop_out_color_en : std_logic;
    signal rop_out_depth_en : std_logic;

    function to_fp16(val : integer) return std_logic_vector is
    begin
        return std_logic_vector(to_signed(val * 65536, 32));
    end function;

    function broadcast4(v : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(127 downto 0);
    begin
        for i in 0 to 3 loop
            r(i*32+31 downto i*32) := v;
        end loop;
        return r;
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

    ---------------------------------------------------------------------------
    -- DUT: tri_setup
    ---------------------------------------------------------------------------
    u_tri_setup : entity work.gfx_tri_setup
        port map (
            clk       => clk,
            rst       => rst,
            in_valid  => ts_in_valid,
            in_x0     => ts_in_x0,
            in_y0     => ts_in_y0,
            in_x1     => ts_in_x1,
            in_y1     => ts_in_y1,
            in_x2     => ts_in_x2,
            in_y2     => ts_in_y2,
            in_z0     => ts_in_z0,
            in_z1     => ts_in_z1,
            in_z2     => ts_in_z2,
            in_w0     => ts_in_w0,
            in_w1     => ts_in_w1,
            in_w2     => ts_in_w2,
            in_tri_id => ts_in_tri_id,
            in_ready  => ts_in_ready,
            out_setup => ts_out_setup,
            out_valid => ts_out_valid,
            out_cull  => ts_out_cull
        );

    ---------------------------------------------------------------------------
    -- DUT: rasterizer
    ---------------------------------------------------------------------------
    u_rasterizer : entity work.gfx_rasterizer
        port map (
            clk       => clk,
            rst       => rst,
            in_setup  => ts_out_setup,
            in_valid  => rast_in_valid,
            in_ready  => rast_in_ready,
            tile_x    => rast_tile_x,
            tile_y    => rast_tile_y,
            out_quad  => rast_out_quad,
            out_valid => rast_out_valid,
            out_ready => rast_out_ready,
            done      => rast_done
        );

    ---------------------------------------------------------------------------
    -- DUT: ROP
    ---------------------------------------------------------------------------
    u_rop : entity work.gfx_rop
        port map (
            clk          => clk,
            rst          => rst,
            frag_valid   => rop_frag_valid,
            frag_mask    => rop_frag_mask,
            frag_x       => rop_frag_x,
            frag_y       => rop_frag_y,
            frag_color   => rop_frag_color,
            frag_depth   => rop_frag_depth,
            frag_ready   => rop_frag_ready,
            db_rd_depth  => rop_db_rd_depth,
            depth_func   => rop_depth_func,
            depth_write  => rop_depth_write,
            blend_mode   => rop_blend_mode,
            out_valid    => rop_out_valid,
            out_mask     => rop_out_mask,
            out_x        => rop_out_x,
            out_y        => rop_out_y,
            out_color    => rop_out_color,
            out_depth    => rop_out_depth,
            out_color_en => rop_out_color_en,
            out_depth_en => rop_out_depth_en
        );

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process
        variable quad_count    : natural;
        variable total_cover   : natural;
        variable saw_done      : boolean;
        variable rop_out_count : natural;
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Single triangle through setup -> rasterizer -> verify
        --   quads emitted
        --   v0=(2,2), v1=(10,2), v2=(2,10) — CCW
        --   area = (10-2)*(10-2) - (2-2)*(2-2) = 64 > 0
        --   Z = 0.5 (0x3F000000), W = 1.0 (0x3F800000)
        -----------------------------------------------------------------
        report "Test 1: Triangle through setup -> rasterizer";
        ts_in_valid  <= '1';
        ts_in_x0 <= to_fp16(2);  ts_in_y0 <= to_fp16(2);
        ts_in_x1 <= to_fp16(10); ts_in_y1 <= to_fp16(2);
        ts_in_x2 <= to_fp16(2);  ts_in_y2 <= to_fp16(10);
        ts_in_z0 <= x"3F000000";
        ts_in_z1 <= x"3F000000";
        ts_in_z2 <= x"3F000000";
        ts_in_w0 <= x"3F800000";
        ts_in_w1 <= x"3F800000";
        ts_in_w2 <= x"3F800000";
        ts_in_tri_id <= x"0001";
        wait until rising_edge(clk);
        ts_in_valid <= '0';

        -- Wait for tri_setup output
        for cyc in 0 to 30 loop
            wait until rising_edge(clk);
            if ts_out_valid = '1' then
                exit;
            end if;
            check(cyc < 30, "T1: timeout waiting for tri_setup output");
        end loop;

        check(ts_out_valid = '1', "T1: tri_setup produced output");
        check(ts_out_cull = '0', "T1: CCW triangle should not be culled");

        -- Feed setup output to rasterizer (it is already on ts_out_setup)
        rast_tile_x   <= x"0000";
        rast_tile_y   <= x"0000";
        rast_out_ready <= '1';
        rast_in_valid <= '1';
        wait until rising_edge(clk);
        rast_in_valid <= '0';

        -- Collect quads from rasterizer
        quad_count  := 0;
        total_cover := 0;
        saw_done    := false;
        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if rast_out_valid = '1' then
                quad_count := quad_count + 1;
                for b in 0 to 3 loop
                    if rast_out_quad.mask(b) = '1' then
                        total_cover := total_cover + 1;
                    end if;
                end loop;
                check(rast_out_quad.tri_id = x"0001",
                      "T1: tri_id mismatch in rasterizer output");
            end if;
            if rast_done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 300, "T1: timeout waiting for rasterizer done");
        end loop;

        check(saw_done, "T1: rasterizer done never seen");
        check(quad_count > 0, "T1: no quads emitted from rasterizer");
        check(total_cover > 0, "T1: no covered pixels");
        report "  T1: rasterizer emitted " & integer'image(quad_count) &
               " quads, " & integer'image(total_cover) & " covered pixels";

        -----------------------------------------------------------------
        -- Test 2: ROP depth test on a directly-fed quad
        --   fragment depth=0.25, buffer depth=1.0, DEPTH_FUNC_LESS => pass
        --   then fragment depth=1.0, buffer depth=0.25 => fail
        -----------------------------------------------------------------
        report "Test 2: ROP depth test pass/fail";

        -- Configure ROP for LESS
        rop_depth_func  <= std_logic_vector(to_unsigned(DEPTH_FUNC_LESS, 3));
        rop_depth_write <= '1';
        rop_blend_mode  <= std_logic_vector(to_unsigned(BLEND_DISABLED, 2));

        -- Sub-test 2a: 0.25 < 1.0 -> pass
        rop_frag_valid  <= '1';
        rop_frag_mask   <= "1111";
        rop_frag_x      <= x"0002";
        rop_frag_y      <= x"0002";
        rop_frag_color  <= broadcast4(x"FF00FF00");
        rop_frag_depth  <= broadcast4(x"3E800000"); -- 0.25
        rop_db_rd_depth <= broadcast4(x"3F800000"); -- 1.0
        wait until rising_edge(clk);
        rop_frag_valid <= '0';
        wait until rising_edge(clk);

        check(rop_out_valid = '1', "T2a: ROP out_valid");
        check(rop_out_mask = "1111", "T2a: all pixels pass (0.25 < 1.0)");
        check(rop_out_color_en = '1', "T2a: color write enabled");
        check(rop_out_depth_en = '1', "T2a: depth write enabled");

        -- Sub-test 2b: 1.0 < 0.25 -> fail
        rop_frag_valid  <= '1';
        rop_frag_mask   <= "1111";
        rop_frag_depth  <= broadcast4(x"3F800000"); -- 1.0
        rop_db_rd_depth <= broadcast4(x"3E800000"); -- 0.25
        wait until rising_edge(clk);
        rop_frag_valid <= '0';
        wait until rising_edge(clk);

        check(rop_out_valid = '1', "T2b: ROP out_valid");
        check(rop_out_mask = "0000", "T2b: all pixels fail (1.0 > 0.25)");

        -----------------------------------------------------------------
        report "=== ALL GFX_PIPELINE TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
