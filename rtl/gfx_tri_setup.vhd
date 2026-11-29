-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_tri_setup.vhd
-- Standard: VHDL-2008
-- Triangle setup: computes edge equations, bounding box, area, backface cull.
-- Input: 3 vertices (screen-space X,Y as fixed-point 16.16, Z/W as float32).
-- Output: tri_setup_t with edge coefficients, bbox, area.
-- Multi-cycle pipeline (~6 cycles per triangle).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity gfx_tri_setup is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;

        -- Input vertices (screen-space, fixed-point 16.16)
        in_valid      : in  std_logic;
        in_x0, in_y0  : in  std_logic_vector(31 downto 0); -- vertex 0
        in_x1, in_y1  : in  std_logic_vector(31 downto 0); -- vertex 1
        in_x2, in_y2  : in  std_logic_vector(31 downto 0); -- vertex 2
        in_z0, in_z1, in_z2 : in  std_logic_vector(31 downto 0); -- depth (float32)
        in_w0, in_w1, in_w2 : in  std_logic_vector(31 downto 0); -- 1/w (float32)
        in_tri_id     : in  std_logic_vector(15 downto 0);
        in_ready      : out std_logic;

        -- Output
        out_setup     : out tri_setup_t;
        out_valid     : out std_logic;
        out_cull      : out std_logic  -- '1' if backface or degenerate
    );
end entity gfx_tri_setup;

architecture rtl of gfx_tri_setup is

    type setup_state_t is (SS_IDLE, SS_EDGE, SS_BBOX, SS_DONE);
    signal state : setup_state_t := SS_IDLE;

    -- Latched inputs
    signal lx0, ly0, lx1, ly1, lx2, ly2 : signed(31 downto 0) := (others => '0');
    signal lz0, lz1, lz2 : std_logic_vector(31 downto 0) := (others => '0');
    signal lw0, lw1, lw2 : std_logic_vector(31 downto 0) := (others => '0');
    signal ltri_id : std_logic_vector(15 downto 0) := (others => '0');

    -- Edge equation: E(x,y) = A*x + B*y + C
    -- Edge 0: v0 -> v1, Edge 1: v1 -> v2, Edge 2: v2 -> v0
    signal e0a, e0b, e0c : signed(31 downto 0) := (others => '0');
    signal e1a, e1b, e1c : signed(31 downto 0) := (others => '0');
    signal e2a, e2b, e2c : signed(31 downto 0) := (others => '0');
    signal area_2x : signed(63 downto 0) := (others => '0');

    -- Bounding box
    signal bx0, by0, bx1, by1 : unsigned(15 downto 0) := (others => '0');

    function smin3(a, b, c : signed(31 downto 0)) return signed is
        variable m : signed(31 downto 0);
    begin
        m := a;
        if b < m then m := b; end if;
        if c < m then m := c; end if;
        return m;
    end function;

    function smax3(a, b, c : signed(31 downto 0)) return signed is
        variable m : signed(31 downto 0);
    begin
        m := a;
        if b > m then m := b; end if;
        if c > m then m := c; end if;
        return m;
    end function;

begin

    in_ready <= '1' when state = SS_IDLE else '0';

    process(clk)
        variable dx01, dy01 : signed(31 downto 0);
        variable dx12, dy12 : signed(31 downto 0);
        variable dx20, dy20 : signed(31 downto 0);
        variable min_x, min_y, max_x, max_y : signed(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state     <= SS_IDLE;
                out_valid <= '0';
                out_cull  <= '0';
                out_setup <= TRI_SETUP_INIT;
            else
                out_valid <= '0';
                out_cull  <= '0';

                case state is
                    when SS_IDLE =>
                        if in_valid = '1' then
                            lx0 <= signed(in_x0);
                            ly0 <= signed(in_y0);
                            lx1 <= signed(in_x1);
                            ly1 <= signed(in_y1);
                            lx2 <= signed(in_x2);
                            ly2 <= signed(in_y2);
                            lz0 <= in_z0;
                            lz1 <= in_z1;
                            lz2 <= in_z2;
                            lw0 <= in_w0;
                            lw1 <= in_w1;
                            lw2 <= in_w2;
                            ltri_id <= in_tri_id;
                            state <= SS_EDGE;
                        end if;

                    when SS_EDGE =>
                        -- Edge equations: A = dy, B = -dx, C = -(A*x0 + B*y0)
                        -- Truncate 64-bit multiply results to 32 bits
                        -- Edge 0: v0 -> v1
                        dy01 := ly1 - ly0;
                        dx01 := lx1 - lx0;
                        e0a <= dy01;
                        e0b <= -dx01;
                        e0c <= -resize(dy01 * lx0 - dx01 * ly0, 32);

                        -- Edge 1: v1 -> v2
                        dy12 := ly2 - ly1;
                        dx12 := lx2 - lx1;
                        e1a <= dy12;
                        e1b <= -dx12;
                        e1c <= -resize(dy12 * lx1 - dx12 * ly1, 32);

                        -- Edge 2: v2 -> v0
                        dy20 := ly0 - ly2;
                        dx20 := lx0 - lx2;
                        e2a <= dy20;
                        e2b <= -dx20;
                        e2c <= -resize(dy20 * lx2 - dx20 * ly2, 32);

                        -- 2x area (cross product) — keep full 64-bit precision
                        -- area_2x = (x1-x0)*(y2-y0) - (x2-x0)*(y1-y0)
                        area_2x <=
                            (lx1 - lx0) * (ly2 - ly0)
                          - (lx2 - lx0) * (ly1 - ly0);

                        state <= SS_BBOX;

                    when SS_BBOX =>
                        -- Compute bounding box (convert from 16.16 to integer pixels)
                        -- Shift right by 16 to get pixel coords
                        min_x := smin3(lx0, lx1, lx2);
                        min_y := smin3(ly0, ly1, ly2);
                        max_x := smax3(lx0, lx1, lx2);
                        max_y := smax3(ly0, ly1, ly2);

                        -- Convert 16.16 fixed point to pixels (floor/ceil)
                        if min_x(31) = '1' then
                            bx0 <= (others => '0');
                        else
                            bx0 <= unsigned(min_x(31 downto 16));
                        end if;
                        if min_y(31) = '1' then
                            by0 <= (others => '0');
                        else
                            by0 <= unsigned(min_y(31 downto 16));
                        end if;
                        bx1 <= unsigned(max_x(31 downto 16));
                        by1 <= unsigned(max_y(31 downto 16));

                        state <= SS_DONE;

                    when SS_DONE =>
                        -- Output results
                        out_setup.valid  <= '1';
                        out_setup.e0_a   <= std_logic_vector(e0a);
                        out_setup.e0_b   <= std_logic_vector(e0b);
                        out_setup.e0_c   <= std_logic_vector(e0c);
                        out_setup.e1_a   <= std_logic_vector(e1a);
                        out_setup.e1_b   <= std_logic_vector(e1b);
                        out_setup.e1_c   <= std_logic_vector(e1c);
                        out_setup.e2_a   <= std_logic_vector(e2a);
                        out_setup.e2_b   <= std_logic_vector(e2b);
                        out_setup.e2_c   <= std_logic_vector(e2c);
                        out_setup.bbox_x0 <= std_logic_vector(bx0);
                        out_setup.bbox_y0 <= std_logic_vector(by0);
                        out_setup.bbox_x1 <= std_logic_vector(bx1);
                        out_setup.bbox_y1 <= std_logic_vector(by1);
                        out_setup.inv_w0 <= lw0;
                        out_setup.inv_w1 <= lw1;
                        out_setup.inv_w2 <= lw2;
                        out_setup.z0 <= lz0;
                        out_setup.z1 <= lz1;
                        out_setup.z2 <= lz2;
                        out_setup.area   <= std_logic_vector(area_2x(31 downto 0));
                        out_setup.tri_id <= ltri_id;

                        -- Backface cull: area <= 0 means degenerate or backfacing
                        if area_2x <= 0 then
                            out_cull <= '1';
                        end if;

                        out_valid <= '1';
                        state <= SS_IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
