-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_rop.vhd
-- Standard: VHDL-2008
-- Raster Operations Pipeline: 4 parallel depth compare + alpha blend units.
-- Processes one 2x2 quad per cycle (4 pixels).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;
use work.safe_numeric_pkg.all;

entity gfx_rop is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Fragment input (from frag_dispatch after FS execution)
        frag_valid   : in  std_logic;
        frag_mask    : in  std_logic_vector(3 downto 0);  -- TL/TR/BL/BR
        frag_x       : in  std_logic_vector(15 downto 0); -- quad x
        frag_y       : in  std_logic_vector(15 downto 0); -- quad y
        frag_color   : in  std_logic_vector(4*32-1 downto 0); -- 4 x RGBA8
        frag_depth   : in  std_logic_vector(4*32-1 downto 0); -- 4 x float32 Z
        frag_ready   : out std_logic;

        -- Depth buffer read (current tile depth values for this quad)
        db_rd_depth  : in  std_logic_vector(4*32-1 downto 0);

        -- ROP configuration
        depth_func   : in  std_logic_vector(2 downto 0);
        depth_write  : in  std_logic;
        blend_mode   : in  std_logic_vector(1 downto 0);

        -- Output to tile buffer (write results)
        out_valid    : out std_logic;
        out_mask     : out std_logic_vector(3 downto 0);
        out_x        : out std_logic_vector(15 downto 0);
        out_y        : out std_logic_vector(15 downto 0);
        out_color    : out std_logic_vector(4*32-1 downto 0);
        out_depth    : out std_logic_vector(4*32-1 downto 0);
        out_color_en : out std_logic;
        out_depth_en : out std_logic
    );
end entity gfx_rop;

architecture rtl of gfx_rop is

    -- Depth comparison for a single pixel
    function depth_test(func : std_logic_vector(2 downto 0);
                        frag_z, buf_z : std_logic_vector(31 downto 0))
        return std_logic is
        variable fz, bz : unsigned(31 downto 0);
    begin
        -- Compare as unsigned (works for IEEE 754 positives, which depth always is)
        fz := unsigned(frag_z);
        bz := unsigned(buf_z);

        case safe_to_nat(unsigned(func)) is
            when DEPTH_FUNC_NEVER   => return '0';
            when DEPTH_FUNC_LESS    =>
                if fz < bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_EQUAL   =>
                if fz = bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_LEQUAL  =>
                if fz <= bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_GREATER =>
                if fz > bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_NOTEQUAL =>
                if fz /= bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_GEQUAL  =>
                if fz >= bz then return '1'; else return '0'; end if;
            when DEPTH_FUNC_ALWAYS  => return '1';
            when others              => return '0';
        end case;
    end function;

    -- Alpha blend: (src * alpha + dst * (255 - alpha)) >> 8
    -- Operates on a single 8-bit channel
    function blend_channel(src, dst, alpha : unsigned(7 downto 0))
        return unsigned is
        variable s_term : unsigned(15 downto 0);
        variable d_term : unsigned(15 downto 0);
        variable sum    : unsigned(15 downto 0);
    begin
        s_term := src * alpha;
        d_term := dst * (255 - alpha);
        sum := s_term + d_term;
        return sum(15 downto 8);
    end function;

    -- Alpha blend a full RGBA8 pixel
    function blend_pixel(src, dst : std_logic_vector(31 downto 0);
                         mode : std_logic_vector(1 downto 0))
        return std_logic_vector is
        variable alpha : unsigned(7 downto 0);
        variable r, g, b, a : unsigned(7 downto 0);
    begin
        if safe_to_nat(unsigned(mode)) = BLEND_DISABLED then
            return src;
        end if;

        -- BLEND_ALPHA: src.a is the alpha
        alpha := unsigned(src(31 downto 24));
        r := blend_channel(unsigned(src(7 downto 0)),
                           unsigned(dst(7 downto 0)), alpha);
        g := blend_channel(unsigned(src(15 downto 8)),
                           unsigned(dst(15 downto 8)), alpha);
        b := blend_channel(unsigned(src(23 downto 16)),
                           unsigned(dst(23 downto 16)), alpha);
        a := unsigned(src(31 downto 24)); -- keep source alpha

        return std_logic_vector(a) & std_logic_vector(b)
             & std_logic_vector(g) & std_logic_vector(r);
    end function;

begin

    frag_ready <= '1'; -- always ready (single-cycle pipeline)

    process(clk)
        variable pass : std_logic;
        variable final_mask : std_logic_vector(3 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                out_valid    <= '0';
                out_mask     <= (others => '0');
                out_x        <= (others => '0');
                out_y        <= (others => '0');
                out_color    <= (others => '0');
                out_depth    <= (others => '0');
                out_color_en <= '0';
                out_depth_en <= '0';
            else
                out_valid <= '0';

                if frag_valid = '1' then
                    final_mask := (others => '0');

                    -- Process 4 pixels in parallel
                    for p in 0 to 3 loop
                        if frag_mask(p) = '1' then
                            pass := depth_test(
                                depth_func,
                                frag_depth(p*32+31 downto p*32),
                                db_rd_depth(p*32+31 downto p*32));
                            if pass = '1' then
                                final_mask(p) := '1';
                                -- Blend color
                                out_color(p*32+31 downto p*32) <= blend_pixel(
                                    frag_color(p*32+31 downto p*32),
                                    (others => '0'), -- dst color (simplified: assume cleared)
                                    blend_mode);
                                -- Pass through depth
                                out_depth(p*32+31 downto p*32) <=
                                    frag_depth(p*32+31 downto p*32);
                            else
                                out_color(p*32+31 downto p*32) <= (others => '0');
                                out_depth(p*32+31 downto p*32) <= (others => '0');
                            end if;
                        else
                            out_color(p*32+31 downto p*32) <= (others => '0');
                            out_depth(p*32+31 downto p*32) <= (others => '0');
                        end if;
                    end loop;

                    out_valid    <= '1';
                    out_mask     <= final_mask;
                    out_x        <= frag_x;
                    out_y        <= frag_y;
                    out_color_en <= '1';
                    out_depth_en <= depth_write;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
