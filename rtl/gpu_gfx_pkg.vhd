-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_gfx_pkg.vhd
-- Standard: VHDL-2008
-- Graphics pipeline constants, record types, and enumerations.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.safe_numeric_pkg.all;

package gpu_gfx_pkg is

    ---------------------------------------------------------------------------
    -- Tile parameters
    ---------------------------------------------------------------------------
    constant TILE_W       : positive := 16;
    constant TILE_H       : positive := 16;
    constant TILE_PIXELS  : positive := TILE_W * TILE_H; -- 256
    constant TILE_QUADS   : positive := (TILE_W / 2) * (TILE_H / 2); -- 64

    ---------------------------------------------------------------------------
    -- Renderpass descriptor (from BEGIN_RENDERPASS command payload)
    ---------------------------------------------------------------------------
    type renderpass_desc_t is record
        fb_base       : std_logic_vector(63 downto 0);
        fb_stride     : std_logic_vector(31 downto 0);
        zb_base       : std_logic_vector(63 downto 0);
        zb_stride     : std_logic_vector(31 downto 0);
        width         : std_logic_vector(15 downto 0);
        height        : std_logic_vector(15 downto 0);
        color_fmt     : std_logic_vector(1 downto 0);
        depth_fmt     : std_logic_vector(1 downto 0);
        depth_func    : std_logic_vector(2 downto 0);
        blend_mode    : std_logic_vector(1 downto 0);
        depth_write   : std_logic;
        color_load_op : std_logic_vector(1 downto 0);
        depth_load_op : std_logic_vector(1 downto 0);
        color_store_op: std_logic;
        depth_store_op: std_logic;
        clear_color   : std_logic_vector(31 downto 0);
        clear_depth   : std_logic_vector(31 downto 0);
    end record;

    constant RENDERPASS_DESC_INIT : renderpass_desc_t := (
        fb_base       => (others => '0'),
        fb_stride     => (others => '0'),
        zb_base       => (others => '0'),
        zb_stride     => (others => '0'),
        width         => (others => '0'),
        height        => (others => '0'),
        color_fmt     => (others => '0'),
        depth_fmt     => (others => '0'),
        depth_func    => (others => '0'),
        blend_mode    => (others => '0'),
        depth_write   => '0',
        color_load_op => (others => '0'),
        depth_load_op => (others => '0'),
        color_store_op=> '0',
        depth_store_op=> '0',
        clear_color   => (others => '0'),
        clear_depth   => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Draw descriptor (from DRAW command payload)
    ---------------------------------------------------------------------------
    type draw_desc_t is record
        vertex_count  : std_logic_vector(31 downto 0);
        first_vertex  : std_logic_vector(31 downto 0);
        index_addr    : std_logic_vector(63 downto 0);
        index_type    : std_logic;  -- 0=U16, 1=U32
        topology      : std_logic;  -- 0=TRI_LIST, 1=TRI_STRIP
        vs_addr       : std_logic_vector(63 downto 0);
        fs_addr       : std_logic_vector(63 downto 0);
        num_varyings  : std_logic_vector(5 downto 0);
        desc_root     : std_logic_vector(31 downto 0);
        param_addr    : std_logic_vector(63 downto 0);
    end record;

    constant DRAW_DESC_INIT : draw_desc_t := (
        vertex_count  => (others => '0'),
        first_vertex  => (others => '0'),
        index_addr    => (others => '0'),
        index_type    => '0',
        topology      => '0',
        vs_addr       => (others => '0'),
        fs_addr       => (others => '0'),
        num_varyings  => (others => '0'),
        desc_root     => (others => '0'),
        param_addr    => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Triangle setup output
    ---------------------------------------------------------------------------
    type tri_setup_t is record
        valid         : std_logic;
        -- Edge equation coefficients (fixed-point 16.16 per edge)
        e0_a, e0_b, e0_c : std_logic_vector(31 downto 0); -- edge 0
        e1_a, e1_b, e1_c : std_logic_vector(31 downto 0); -- edge 1
        e2_a, e2_b, e2_c : std_logic_vector(31 downto 0); -- edge 2
        -- Bounding box in screen pixels
        bbox_x0, bbox_y0 : std_logic_vector(15 downto 0);
        bbox_x1, bbox_y1 : std_logic_vector(15 downto 0);
        -- Per-vertex 1/w (float32) for perspective correction
        inv_w0, inv_w1, inv_w2 : std_logic_vector(31 downto 0);
        -- Per-vertex Z (float32) for depth interpolation
        z0, z1, z2 : std_logic_vector(31 downto 0);
        -- Area (fixed-point, for backface/degenerate test)
        area : std_logic_vector(31 downto 0);
        -- Triangle ID
        tri_id : std_logic_vector(15 downto 0);
    end record;

    constant TRI_SETUP_INIT : tri_setup_t := (
        valid => '0',
        e0_a  => (others => '0'), e0_b  => (others => '0'), e0_c  => (others => '0'),
        e1_a  => (others => '0'), e1_b  => (others => '0'), e1_c  => (others => '0'),
        e2_a  => (others => '0'), e2_b  => (others => '0'), e2_c  => (others => '0'),
        bbox_x0 => (others => '0'), bbox_y0 => (others => '0'),
        bbox_x1 => (others => '0'), bbox_y1 => (others => '0'),
        inv_w0 => (others => '0'), inv_w1 => (others => '0'), inv_w2 => (others => '0'),
        z0 => (others => '0'), z1 => (others => '0'), z2 => (others => '0'),
        area => (others => '0'),
        tri_id => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Fragment quad (2x2 pixel group) — output from rasterizer
    ---------------------------------------------------------------------------
    type frag_quad_t is record
        valid       : std_logic;
        mask        : std_logic_vector(3 downto 0);  -- TL/TR/BL/BR coverage
        x           : std_logic_vector(15 downto 0); -- quad top-left x
        y           : std_logic_vector(15 downto 0); -- quad top-left y
        -- Per-pixel barycentrics (float32, 4 pixels × 3 bary = 12 values)
        bary_i      : std_logic_vector(4*32-1 downto 0); -- lambda1 per pixel
        bary_j      : std_logic_vector(4*32-1 downto 0); -- lambda2 per pixel
        -- Per-pixel Z (float32)
        z           : std_logic_vector(4*32-1 downto 0);
        tri_id      : std_logic_vector(15 downto 0);
    end record;

    constant FRAG_QUAD_INIT : frag_quad_t := (
        valid  => '0',
        mask   => (others => '0'),
        x      => (others => '0'),
        y      => (others => '0'),
        bary_i => (others => '0'),
        bary_j => (others => '0'),
        z      => (others => '0'),
        tri_id => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Parameter buffer header (written per-draw, read by frag_dispatch).
    -- RTL-internal; distinct from the ordo spec's pb_header_t (vertex
    -- parameter block, generated into gpu_types_gen_pkg).
    ---------------------------------------------------------------------------
    type pb_param_hdr_t is record
        tri_count     : std_logic_vector(15 downto 0);
        varying_count : std_logic_vector(5 downto 0);
        fs_addr       : std_logic_vector(63 downto 0);
        desc_root     : std_logic_vector(31 downto 0);
        param_addr    : std_logic_vector(63 downto 0);
    end record;

    constant PB_PARAM_HDR_INIT : pb_param_hdr_t := (
        tri_count     => (others => '0'),
        varying_count => (others => '0'),
        fs_addr       => (others => '0'),
        desc_root     => (others => '0'),
        param_addr    => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Varying descriptor (per-varying interpolation mode)
    ---------------------------------------------------------------------------
    type varying_desc_t is record
        mode : std_logic_vector(1 downto 0); -- INTERP_SMOOTH/FLAT/NOPERSPECTIVE
    end record;

    type varying_desc_array_t is array (natural range <>) of varying_desc_t;

    ---------------------------------------------------------------------------
    -- Float32 <-> signed 16.16 fixed-point conversions
    ---------------------------------------------------------------------------
    function fp32_to_s16_16(f : std_logic_vector(31 downto 0))
        return signed;
    function s16_16_to_fp32(v : signed(31 downto 0))
        return std_logic_vector;

end package gpu_gfx_pkg;

package body gpu_gfx_pkg is

    ---------------------------------------------------------------------------
    -- Convert IEEE 754 float32 to signed 16.16 fixed-point.
    -- Handles zero, denormals (as zero), overflow (saturate).
    ---------------------------------------------------------------------------
    function fp32_to_s16_16(f : std_logic_vector(31 downto 0))
        return signed is
        variable sgn       : std_logic;
        variable exp_v     : integer;
        variable mant      : unsigned(23 downto 0);  -- with implicit leading 1
        variable shift_amt : integer;
        variable mag       : unsigned(31 downto 0);
        variable result    : signed(31 downto 0);
    begin
        sgn   := f(31);
        exp_v := safe_to_nat(unsigned(f(30 downto 23)));

        -- Zero or denormal
        if exp_v = 0 then
            return to_signed(0, 32);
        end if;

        mant := unsigned('1' & f(22 downto 0));

        -- shift_amt = exp - 134, where 134 = 127 (bias) + 23 (mant bits) - 16 (frac bits)
        shift_amt := exp_v - 134;

        -- Overflow: saturate
        if shift_amt > 7 then
            if sgn = '0' then
                return signed'(x"7FFFFFFF");
            else
                return signed'(x"80000000");
            end if;
        end if;

        -- Compute magnitude
        if shift_amt >= 0 then
            mag := resize(mant, 32);
            mag := shift_left(mag, shift_amt);
        elsif (-shift_amt) >= 24 then
            mag := (others => '0');
        else
            mag := resize(shift_right(mant, -shift_amt), 32);
        end if;

        -- Apply sign
        if sgn = '0' then
            result := signed(mag);
        else
            result := -signed(mag);
        end if;

        return result;
    end function;

    ---------------------------------------------------------------------------
    -- Convert signed 16.16 fixed-point to IEEE 754 float32.
    -- Handles zero, negative values, full mantissa precision.
    ---------------------------------------------------------------------------
    function s16_16_to_fp32(v : signed(31 downto 0))
        return std_logic_vector is
        variable sgn     : std_logic;
        variable mag     : unsigned(31 downto 0);
        variable shifted : unsigned(31 downto 0);
        variable msb_pos : natural range 0 to 31;
        variable exp_v   : unsigned(7 downto 0);
    begin
        if v = 0 then
            return x"00000000";
        end if;

        if v < 0 then
            sgn := '1';
            mag := unsigned(-v);
        else
            sgn := '0';
            mag := unsigned(v);
        end if;

        -- Find MSB position
        msb_pos := 0;
        for i in 31 downto 0 loop
            if mag(i) = '1' then
                msb_pos := i;
                exit;
            end if;
        end loop;

        -- Normalize: shift so MSB is at bit 31
        shifted := shift_left(mag, 31 - msb_pos);

        -- Exponent: bit msb_pos represents 2^(msb_pos-16), exp = msb_pos-16+127
        exp_v := to_unsigned(msb_pos + 111, 8);

        -- Mantissa: 23 bits below the implicit leading 1
        return sgn & std_logic_vector(exp_v) &
               std_logic_vector(shifted(30 downto 8));
    end function;

end package body gpu_gfx_pkg;
