-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_rasterizer.vhd
-- Standard: VHDL-2008
-- Edge-function tile rasterizer.  Iterates 2x2 quads within the triangle's
-- bounding box (clamped to a 16x16 tile).  Evaluates three edge equations
-- E(x,y) = A*x + B*y + C at each sample and applies the top-left fill rule.
-- Outputs per-pixel barycentrics as fixed-point 16.16 and per-pixel Z as
-- float32 (pass-through from tri_setup).
-- Throughput: 1 quad/cycle when output is ready.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.gpu_isa_pkg.all;

entity gfx_rasterizer is
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;

        -- Input: triangle setup data
        in_setup  : in  tri_setup_t;
        in_valid  : in  std_logic;
        in_ready  : out std_logic;

        -- Tile origin in pixels (which 16x16 tile)
        tile_x    : in  std_logic_vector(15 downto 0);
        tile_y    : in  std_logic_vector(15 downto 0);

        -- Output: fragment quad
        out_quad  : out frag_quad_t;
        out_valid : out std_logic;
        out_ready : in  std_logic;

        -- Pulse high for one cycle when triangle is complete
        done      : out std_logic
    );
end entity gfx_rasterizer;

architecture rtl of gfx_rasterizer is

    type rast_state_t is (RS_IDLE, RS_SETUP, RS_WALK, RS_EMIT, RS_DONE);
    signal state : rast_state_t := RS_IDLE;

    -- Latched triangle setup
    signal setup_r : tri_setup_t := TRI_SETUP_INIT;

    -- Tile-clamped bounding box in pixels (inclusive, quad-aligned)
    signal walk_x0, walk_y0 : unsigned(15 downto 0) := (others => '0');
    signal walk_x1, walk_y1 : unsigned(15 downto 0) := (others => '0');

    -- Current quad position (top-left pixel of the 2x2 quad)
    signal cur_x, cur_y : unsigned(15 downto 0) := (others => '0');

    -- Edge equation coefficients (signed 32-bit, fixed-point 16.16)
    signal ea, eb, ec : signed(31 downto 0) := (others => '0');  -- edge 0
    signal fa, fb, fc : signed(31 downto 0) := (others => '0');  -- edge 1
    signal ga, gb, gc : signed(31 downto 0) := (others => '0');  -- edge 2

    -- Z interpolation (16.16 fixed-point)
    signal z0_fix : signed(31 downto 0) := (others => '0');
    signal dz_i   : signed(31 downto 0) := (others => '0');  -- z1-z0
    signal dz_j   : signed(31 downto 0) := (others => '0');  -- z2-z0

    -- Registered output quad
    signal quad_r     : frag_quad_t := FRAG_QUAD_INIT;
    signal quad_valid : std_logic   := '0';

    ---------------------------------------------------------------------------
    -- Evaluate one edge at pixel (px, py).
    -- Edge coefficients are fixed-point 16.16.
    -- We convert integer pixel coords to 16.16 then compute A*x + B*y + C.
    -- The 64-bit products are shifted right 16 to keep a 32-bit 16.16 result.
    ---------------------------------------------------------------------------
    function edge_fn(a, b, c : signed(31 downto 0);
                     px, py  : unsigned(15 downto 0))
        return signed is
        variable xfp : signed(31 downto 0);
        variable yfp : signed(31 downto 0);
        variable ax  : signed(63 downto 0);
        variable by  : signed(63 downto 0);
    begin
        -- Pixel coord to fixed-point 16.16
        xfp := signed(resize(px, 32)) sll 16;
        yfp := signed(resize(py, 32)) sll 16;

        ax := a * xfp;
        by := b * yfp;

        -- Shift 64-bit product right 16, keep lower 32 bits, add C
        return resize(shift_right(ax + by, 16), 32) + c;
    end function;

    ---------------------------------------------------------------------------
    -- Top-left fill rule.
    -- Coverage passes when E > 0, or E = 0 and the edge is "top-left".
    -- Top edge: A = 0 and B < 0.  Left edge: A > 0.
    ---------------------------------------------------------------------------
    function edge_pass(val : signed(31 downto 0);
                       a, b : signed(31 downto 0))
        return std_logic is
    begin
        if val > 0 then
            return '1';
        elsif val = 0 then
            if (a = 0 and b < 0) or (a > 0) then
                return '1';
            end if;
        end if;
        return '0';
    end function;

    ---------------------------------------------------------------------------
    -- Barycentric weight: edge_value / area, result as fixed-point 16.16.
    ---------------------------------------------------------------------------
    function bary_weight(e_val : signed(31 downto 0);
                         area  : signed(31 downto 0))
        return std_logic_vector is
        variable num : signed(47 downto 0);
        variable res : signed(47 downto 0);
    begin
        if area = 0 then
            return (31 downto 0 => '0');
        end if;
        num := resize(e_val, 48) sll 16;
        res := num / resize(area, 48);
        return std_logic_vector(res(31 downto 0));
    end function;

    ---------------------------------------------------------------------------
    -- Interpolate Z: z0 + (bary_i * dz_i + bary_j * dz_j) >> 16
    -- All inputs are signed 16.16 fixed-point; result is float32.
    ---------------------------------------------------------------------------
    function interp_z(z0, dzi, dzj, bi, bj : signed(31 downto 0))
        return std_logic_vector is
        variable prod_i : signed(63 downto 0);
        variable prod_j : signed(63 downto 0);
        variable z_fix  : signed(31 downto 0);
    begin
        prod_i := bi * dzi;
        prod_j := bj * dzj;
        z_fix  := z0 + resize(shift_right(prod_i, 16), 32)
                     + resize(shift_right(prod_j, 16), 32);
        return s16_16_to_fp32(z_fix);
    end function;

begin

    in_ready  <= '1' when state = RS_IDLE else '0';
    out_valid <= quad_valid;
    out_quad  <= quad_r;

    process(clk)
        variable tile_ox, tile_oy : unsigned(15 downto 0);
        variable bb_x0, bb_y0     : unsigned(15 downto 0);
        variable bb_x1, bb_y1     : unsigned(15 downto 0);
        variable px, py           : unsigned(15 downto 0);
        variable e0, e1, e2       : signed(31 downto 0);
        variable pass             : std_logic_vector(3 downto 0);
        variable any_covered      : boolean;
        variable area_s           : signed(31 downto 0);
        variable v_z0, v_z1, v_z2 : signed(31 downto 0);
        variable bi_v, bj_v       : signed(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state      <= RS_IDLE;
                quad_valid <= '0';
                quad_r     <= FRAG_QUAD_INIT;
                done       <= '0';
                setup_r    <= TRI_SETUP_INIT;
                cur_x      <= (others => '0');
                cur_y      <= (others => '0');
                walk_x0    <= (others => '0');
                walk_y0    <= (others => '0');
                walk_x1    <= (others => '0');
                walk_y1    <= (others => '0');
                ea <= (others => '0'); eb <= (others => '0');
                ec <= (others => '0');
                fa <= (others => '0'); fb <= (others => '0');
                fc <= (others => '0');
                ga <= (others => '0'); gb <= (others => '0');
                gc <= (others => '0');
                z0_fix <= (others => '0');
                dz_i   <= (others => '0');
                dz_j   <= (others => '0');
            else
                done <= '0';

                case state is
                    -------------------------------------------------------
                    -- IDLE: latch triangle and edge coefficients
                    -------------------------------------------------------
                    when RS_IDLE =>
                        if in_valid = '1' then
                            setup_r <= in_setup;

                            ea <= signed(in_setup.e0_a);
                            eb <= signed(in_setup.e0_b);
                            ec <= signed(in_setup.e0_c);
                            fa <= signed(in_setup.e1_a);
                            fb <= signed(in_setup.e1_b);
                            fc <= signed(in_setup.e1_c);
                            ga <= signed(in_setup.e2_a);
                            gb <= signed(in_setup.e2_b);
                            gc <= signed(in_setup.e2_c);

                            -- Convert vertex Z to 16.16 fixed-point, compute deltas
                            v_z0 := fp32_to_s16_16(in_setup.z0);
                            v_z1 := fp32_to_s16_16(in_setup.z1);
                            v_z2 := fp32_to_s16_16(in_setup.z2);
                            z0_fix <= v_z0;
                            dz_i   <= v_z1 - v_z0;
                            dz_j   <= v_z2 - v_z0;

                            state <= RS_SETUP;
                        end if;

                    -------------------------------------------------------
                    -- SETUP: compute walking bounds clamped to tile
                    -------------------------------------------------------
                    when RS_SETUP =>
                        tile_ox := unsigned(tile_x);
                        tile_oy := unsigned(tile_y);

                        bb_x0 := unsigned(setup_r.bbox_x0);
                        bb_y0 := unsigned(setup_r.bbox_y0);
                        bb_x1 := unsigned(setup_r.bbox_x1);
                        bb_y1 := unsigned(setup_r.bbox_y1);

                        -- Clamp bbox to tile region
                        if bb_x0 < tile_ox then
                            walk_x0 <= tile_ox;
                        else
                            walk_x0 <= bb_x0;
                        end if;

                        if bb_y0 < tile_oy then
                            walk_y0 <= tile_oy;
                        else
                            walk_y0 <= bb_y0;
                        end if;

                        if bb_x1 > tile_ox + TILE_W - 1 then
                            walk_x1 <= tile_ox + TILE_W - 1;
                        else
                            walk_x1 <= bb_x1;
                        end if;

                        if bb_y1 > tile_oy + TILE_H - 1 then
                            walk_y1 <= tile_oy + TILE_H - 1;
                        else
                            walk_y1 <= bb_y1;
                        end if;

                        -- Align start to even (quad-aligned) coords
                        if bb_x0 < tile_ox then
                            cur_x <= tile_ox(15 downto 1) & '0';
                        else
                            cur_x <= bb_x0(15 downto 1) & '0';
                        end if;

                        if bb_y0 < tile_oy then
                            cur_y <= tile_oy(15 downto 1) & '0';
                        else
                            cur_y <= bb_y0(15 downto 1) & '0';
                        end if;

                        state <= RS_WALK;

                    -------------------------------------------------------
                    -- WALK: evaluate edges for the current 2x2 quad
                    -------------------------------------------------------
                    when RS_WALK =>
                        if cur_y > walk_y1 then
                            state <= RS_DONE;
                        else
                            any_covered := false;
                            pass := (others => '0');
                            area_s := signed(setup_r.area);

                            -- TL pixel (cur_x, cur_y) = index 0
                            px := cur_x;
                            py := cur_y;
                            e0 := edge_fn(ea, eb, ec, px, py);
                            e1 := edge_fn(fa, fb, fc, px, py);
                            e2 := edge_fn(ga, gb, gc, px, py);
                            if edge_pass(e0, ea, eb) = '1' and
                               edge_pass(e1, fa, fb) = '1' and
                               edge_pass(e2, ga, gb) = '1' then
                                pass(0) := '1';
                                any_covered := true;
                                bi_v := signed(bary_weight(e1, area_s));
                                bj_v := signed(bary_weight(e2, area_s));
                                quad_r.bary_i(31 downto 0) <=
                                    std_logic_vector(bi_v);
                                quad_r.bary_j(31 downto 0) <=
                                    std_logic_vector(bj_v);
                                quad_r.z(31 downto 0) <=
                                    interp_z(z0_fix, dz_i, dz_j, bi_v, bj_v);
                            else
                                quad_r.bary_i(31 downto 0) <=
                                    (others => '0');
                                quad_r.bary_j(31 downto 0) <=
                                    (others => '0');
                                quad_r.z(31 downto 0) <= (others => '0');
                            end if;

                            -- TR pixel (cur_x+1, cur_y) = index 1
                            px := cur_x + 1;
                            py := cur_y;
                            e0 := edge_fn(ea, eb, ec, px, py);
                            e1 := edge_fn(fa, fb, fc, px, py);
                            e2 := edge_fn(ga, gb, gc, px, py);
                            if edge_pass(e0, ea, eb) = '1' and
                               edge_pass(e1, fa, fb) = '1' and
                               edge_pass(e2, ga, gb) = '1' then
                                pass(1) := '1';
                                any_covered := true;
                                bi_v := signed(bary_weight(e1, area_s));
                                bj_v := signed(bary_weight(e2, area_s));
                                quad_r.bary_i(63 downto 32) <=
                                    std_logic_vector(bi_v);
                                quad_r.bary_j(63 downto 32) <=
                                    std_logic_vector(bj_v);
                                quad_r.z(63 downto 32) <=
                                    interp_z(z0_fix, dz_i, dz_j, bi_v, bj_v);
                            else
                                quad_r.bary_i(63 downto 32) <=
                                    (others => '0');
                                quad_r.bary_j(63 downto 32) <=
                                    (others => '0');
                                quad_r.z(63 downto 32) <= (others => '0');
                            end if;

                            -- BL pixel (cur_x, cur_y+1) = index 2
                            px := cur_x;
                            py := cur_y + 1;
                            e0 := edge_fn(ea, eb, ec, px, py);
                            e1 := edge_fn(fa, fb, fc, px, py);
                            e2 := edge_fn(ga, gb, gc, px, py);
                            if edge_pass(e0, ea, eb) = '1' and
                               edge_pass(e1, fa, fb) = '1' and
                               edge_pass(e2, ga, gb) = '1' then
                                pass(2) := '1';
                                any_covered := true;
                                bi_v := signed(bary_weight(e1, area_s));
                                bj_v := signed(bary_weight(e2, area_s));
                                quad_r.bary_i(95 downto 64) <=
                                    std_logic_vector(bi_v);
                                quad_r.bary_j(95 downto 64) <=
                                    std_logic_vector(bj_v);
                                quad_r.z(95 downto 64) <=
                                    interp_z(z0_fix, dz_i, dz_j, bi_v, bj_v);
                            else
                                quad_r.bary_i(95 downto 64) <=
                                    (others => '0');
                                quad_r.bary_j(95 downto 64) <=
                                    (others => '0');
                                quad_r.z(95 downto 64) <= (others => '0');
                            end if;

                            -- BR pixel (cur_x+1, cur_y+1) = index 3
                            px := cur_x + 1;
                            py := cur_y + 1;
                            e0 := edge_fn(ea, eb, ec, px, py);
                            e1 := edge_fn(fa, fb, fc, px, py);
                            e2 := edge_fn(ga, gb, gc, px, py);
                            if edge_pass(e0, ea, eb) = '1' and
                               edge_pass(e1, fa, fb) = '1' and
                               edge_pass(e2, ga, gb) = '1' then
                                pass(3) := '1';
                                any_covered := true;
                                bi_v := signed(bary_weight(e1, area_s));
                                bj_v := signed(bary_weight(e2, area_s));
                                quad_r.bary_i(127 downto 96) <=
                                    std_logic_vector(bi_v);
                                quad_r.bary_j(127 downto 96) <=
                                    std_logic_vector(bj_v);
                                quad_r.z(127 downto 96) <=
                                    interp_z(z0_fix, dz_i, dz_j, bi_v, bj_v);
                            else
                                quad_r.bary_i(127 downto 96) <=
                                    (others => '0');
                                quad_r.bary_j(127 downto 96) <=
                                    (others => '0');
                                quad_r.z(127 downto 96) <=
                                    (others => '0');
                            end if;

                            quad_r.valid  <= '1';
                            quad_r.mask   <= pass;
                            quad_r.x      <= std_logic_vector(cur_x);
                            quad_r.y      <= std_logic_vector(cur_y);
                            quad_r.tri_id <= setup_r.tri_id;

                            if any_covered then
                                quad_valid <= '1';
                                state      <= RS_EMIT;
                            else
                                -- Empty quad, advance without emitting
                                quad_valid <= '0';
                                if cur_x + 2 <= walk_x1 then
                                    cur_x <= cur_x + 2;
                                else
                                    cur_x <= walk_x0(15 downto 1) & '0';
                                    cur_y <= cur_y + 2;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- EMIT: hold output until downstream accepts
                    -------------------------------------------------------
                    when RS_EMIT =>
                        if quad_valid = '1' and out_ready = '1' then
                            quad_valid <= '0';

                            -- Advance to next 2x2 quad
                            if cur_x + 2 <= walk_x1 then
                                cur_x <= cur_x + 2;
                            else
                                cur_x <= walk_x0(15 downto 1) & '0';
                                cur_y <= cur_y + 2;
                            end if;

                            state <= RS_WALK;
                        end if;

                    -------------------------------------------------------
                    -- DONE: pulse done, return to idle
                    -------------------------------------------------------
                    when RS_DONE =>
                        quad_valid <= '0';
                        done       <= '1';
                        state      <= RS_IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
