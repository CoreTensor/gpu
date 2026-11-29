-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_hiz.vhd
-- Standard: VHDL-2008
-- Hi-Z coarse depth test per 4x4 block within a 16x16 tile.
-- The tile is divided into a 4x4 grid of 4x4-pixel blocks (16 blocks total).
-- Each block stores a conservative min/max float32 depth.
-- Incoming quads are tested against the block's stored max depth; quads that
-- cannot possibly pass are rejected early.  After passing, the block's
-- min/max are updated.  The clear input resets all blocks to max depth (1.0).
-- Single-cycle test latency.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.gpu_isa_pkg.all;
use work.safe_numeric_pkg.all;

entity gfx_hiz is
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;

        -- Input quad from rasterizer
        in_quad    : in  frag_quad_t;
        in_valid   : in  std_logic;

        -- Result: '1' = quad passed coarse test, '0' = rejected
        pass       : out std_logic;

        -- Clear all blocks to max depth (float32 1.0 = 0x3F800000)
        clear      : in  std_logic;

        -- Depth comparison function (same encoding as renderpass_desc_t)
        depth_func : in  std_logic_vector(2 downto 0)
    );
end entity gfx_hiz;

architecture rtl of gfx_hiz is

    ---------------------------------------------------------------------------
    -- 16x16 tile / 4x4 blocks = 4 blocks per axis = 16 blocks total.
    -- Each block stores min and max depth as float32.
    ---------------------------------------------------------------------------
    constant BLOCKS_X   : positive := TILE_W / 4;  -- 4
    constant BLOCKS_Y   : positive := TILE_H / 4;  -- 4
    constant NUM_BLOCKS : positive := BLOCKS_X * BLOCKS_Y; -- 16

    -- Float32 representation of 1.0 (the "far" clear value)
    constant FLOAT32_ONE  : std_logic_vector(31 downto 0) := x"3F800000";
    -- Float32 representation of 0.0 (the "near" clear value)
    constant FLOAT32_ZERO : std_logic_vector(31 downto 0) := x"00000000";

    type depth_array_t is array (0 to NUM_BLOCKS - 1)
        of std_logic_vector(31 downto 0);

    signal block_min : depth_array_t := (others => FLOAT32_ZERO);
    signal block_max : depth_array_t := (others => FLOAT32_ONE);

    -- Clear counter
    signal clr_active : std_logic := '0';
    signal clr_idx    : unsigned(3 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Float32 unsigned comparison (works for non-negative IEEE 754 values).
    -- Returns '1' when a < b.
    ---------------------------------------------------------------------------
    function flt_lt(a, b : std_logic_vector(31 downto 0))
        return std_logic is
    begin
        if unsigned(a) < unsigned(b) then
            return '1';
        else
            return '0';
        end if;
    end function;

    function flt_gt(a, b : std_logic_vector(31 downto 0))
        return std_logic is
    begin
        if unsigned(a) > unsigned(b) then
            return '1';
        else
            return '0';
        end if;
    end function;

    ---------------------------------------------------------------------------
    -- Coarse depth test: given the depth function and the quad's
    -- representative depth, check against the block's stored max.
    -- For LESS/LEQUAL the quad passes if its min Z < block max.
    -- For GREATER/GEQUAL the quad passes if its max Z > block min.
    -- ALWAYS passes, NEVER rejects, EQUAL/NOTEQUAL are conservative (pass).
    ---------------------------------------------------------------------------
    function coarse_pass(func      : std_logic_vector(2 downto 0);
                         quad_zmin : std_logic_vector(31 downto 0);
                         quad_zmax : std_logic_vector(31 downto 0);
                         blk_min   : std_logic_vector(31 downto 0);
                         blk_max   : std_logic_vector(31 downto 0))
        return std_logic is
    begin
        case safe_to_nat(unsigned(func)) is
            when DEPTH_FUNC_NEVER =>
                return '0';
            when DEPTH_FUNC_LESS =>
                -- Quad can pass if its minimum Z < block stored max
                return flt_lt(quad_zmin, blk_max);
            when DEPTH_FUNC_LEQUAL =>
                -- Quad can pass if its minimum Z <= block stored max
                if unsigned(quad_zmin) <= unsigned(blk_max) then
                    return '1';
                else
                    return '0';
                end if;
            when DEPTH_FUNC_GREATER =>
                return flt_gt(quad_zmax, blk_min);
            when DEPTH_FUNC_GEQUAL =>
                if unsigned(quad_zmax) >= unsigned(blk_min) then
                    return '1';
                else
                    return '0';
                end if;
            when others =>
                -- EQUAL, NOTEQUAL, ALWAYS: conservative pass
                return '1';
        end case;
    end function;

    ---------------------------------------------------------------------------
    -- Compute block index from quad pixel coordinates.
    -- Quad x/y is the top-left of the 2x2; the block is (x/4, y/4).
    ---------------------------------------------------------------------------
    function block_index(qx, qy : std_logic_vector(15 downto 0))
        return natural is
        variable bx, by : natural;
    begin
        bx := safe_to_nat(unsigned(qx(3 downto 2)));  -- bits [3:2] = x/4
        by := safe_to_nat(unsigned(qy(3 downto 2)));
        return by * BLOCKS_X + bx;
    end function;

    ---------------------------------------------------------------------------
    -- Return the minimum of two float32 (non-negative) values.
    ---------------------------------------------------------------------------
    function flt_min(a, b : std_logic_vector(31 downto 0))
        return std_logic_vector is
    begin
        if unsigned(a) < unsigned(b) then
            return a;
        else
            return b;
        end if;
    end function;

    ---------------------------------------------------------------------------
    -- Return the maximum of two float32 (non-negative) values.
    ---------------------------------------------------------------------------
    function flt_max(a, b : std_logic_vector(31 downto 0))
        return std_logic_vector is
    begin
        if unsigned(a) > unsigned(b) then
            return a;
        else
            return b;
        end if;
    end function;

begin

    process(clk)
        variable bidx     : natural range 0 to NUM_BLOCKS - 1;
        variable qz_min   : std_logic_vector(31 downto 0);
        variable qz_max   : std_logic_vector(31 downto 0);
        variable test_ok  : std_logic;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                pass       <= '0';
                clr_active <= '0';
                clr_idx    <= (others => '0');
                block_min  <= (others => FLOAT32_ZERO);
                block_max  <= (others => FLOAT32_ONE);
            else
                pass <= '0';

                ---------------------------------------------------------------
                -- Clear FSM: reset one block per cycle
                ---------------------------------------------------------------
                if clear = '1' then
                    clr_active <= '1';
                    clr_idx    <= (others => '0');
                end if;

                if clr_active = '1' then
                    block_min(safe_to_nat(clr_idx)) <= FLOAT32_ZERO;
                    block_max(safe_to_nat(clr_idx)) <= FLOAT32_ONE;
                    if clr_idx = NUM_BLOCKS - 1 then
                        clr_active <= '0';
                    else
                        clr_idx <= clr_idx + 1;
                    end if;
                end if;

                ---------------------------------------------------------------
                -- Coarse depth test (single cycle)
                ---------------------------------------------------------------
                if in_valid = '1' and clr_active = '0' then
                    if in_quad.mask = "0000" then
                        -- No valid pixels: conservative pass, don't update block
                        pass <= '1';
                    else
                        bidx := block_index(in_quad.x, in_quad.y);

                        -- Compute min/max Z across the 4 quad pixels
                        qz_min := in_quad.z(31 downto 0);
                        qz_max := in_quad.z(31 downto 0);
                        for p in 1 to 3 loop
                            if in_quad.mask(p) = '1' then
                                qz_min := flt_min(qz_min,
                                    in_quad.z(p*32+31 downto p*32));
                                qz_max := flt_max(qz_max,
                                    in_quad.z(p*32+31 downto p*32));
                            end if;
                        end loop;

                        -- Only use mask(0) pixel as seed if it is valid
                        if in_quad.mask(0) = '0' then
                            -- Re-seed from first valid pixel
                            for p in 1 to 3 loop
                                if in_quad.mask(p) = '1' then
                                    qz_min := in_quad.z(p*32+31 downto p*32);
                                    qz_max := in_quad.z(p*32+31 downto p*32);
                                    exit;
                                end if;
                            end loop;
                            -- Recompute with proper seed
                            for p in 0 to 3 loop
                                if in_quad.mask(p) = '1' then
                                    qz_min := flt_min(qz_min,
                                        in_quad.z(p*32+31 downto p*32));
                                    qz_max := flt_max(qz_max,
                                        in_quad.z(p*32+31 downto p*32));
                                end if;
                            end loop;
                        end if;

                        test_ok := coarse_pass(depth_func, qz_min, qz_max,
                                               block_min(bidx), block_max(bidx));
                        pass <= test_ok;

                        -- Update stored min/max on pass
                        if test_ok = '1' then
                            block_min(bidx) <= flt_min(block_min(bidx), qz_min);
                            block_max(bidx) <= flt_max(block_max(bidx), qz_max);
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
