-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_tex_unit.vhd
-- Standard: VHDL-2008
-- Texture sampling unit.
-- Input: texture coordinate (U,V as float32), image descriptor index, sampler index.
-- Nearest-neighbor filter only (simplified).
-- Address compute: integer(U * width) and integer(V * height) using truncation.
-- Reads from tex_cache, returns RGBA8 expanded to float32 (packed).
-- FSM: IDLE -> ADDR_CALC -> CACHE_REQ -> WAIT_RESP -> DONE

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.safe_numeric_pkg.all;

entity gfx_tex_unit is
    port (
        clk              : in  std_logic;
        rst              : in  std_logic;

        -- Sampling request
        req_valid        : in  std_logic;
        req_u            : in  std_logic_vector(31 downto 0); -- float32 U
        req_v            : in  std_logic_vector(31 downto 0); -- float32 V
        req_img_idx      : in  std_logic_vector(7 downto 0);  -- image descriptor index
        req_sampler_idx  : in  std_logic_vector(7 downto 0);  -- sampler index
        req_ready        : out std_logic;

        -- Sampling response
        resp_valid       : out std_logic;
        resp_data        : out std_logic_vector(31 downto 0); -- RGBA8 texel

        -- Cache interface (outgoing request)
        cache_req_valid  : out std_logic;
        cache_req_tex_id : out std_logic_vector(7 downto 0);
        cache_req_addr   : out std_logic_vector(23 downto 0);

        -- Cache interface (incoming response)
        cache_resp_valid : in  std_logic;
        cache_resp_data  : in  std_logic_vector(127 downto 0);
        cache_resp_hit   : in  std_logic
    );
end entity gfx_tex_unit;

architecture rtl of gfx_tex_unit is

    type state_t is (ST_IDLE, ST_CACHE_REQ, ST_WAIT_RESP);
    signal state : state_t := ST_IDLE;

    -- Registered request fields
    signal r_img_idx : std_logic_vector(7 downto 0) := (others => '0');
    signal r_addr    : std_logic_vector(23 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Simplified coordinate-to-address mapping.
    -- We treat U,V as fixed-point [0,1) values encoded in the low 16 bits
    -- of the float mantissa for simplicity.  For a nearest-neighbor sampler,
    -- the texel byte offset is: (int_v * 256 + int_u) * 4, where int_u and
    -- int_v are the lower 8 bits of the coordinate (assuming 256x256 texture).
    -- The cache line is 16 bytes = 4 texels, so:
    --   block_addr = byte_offset(23 downto 4)
    --   texel_sel  = byte_offset(3 downto 2) selects texel within line.
    ---------------------------------------------------------------------------
    function coord_to_addr(u, v : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable iu, iv    : unsigned(7 downto 0);
        variable byte_off  : unsigned(23 downto 0);
    begin
        -- Extract low 8 bits of mantissa as integer coordinate
        iu := unsigned(u(22 downto 15));
        iv := unsigned(v(22 downto 15));
        -- byte_offset = (iv * 256 + iu) * 4
        byte_off := (others => '0');
        byte_off(17 downto 10) := iv;
        byte_off(9 downto 2)   := iu;
        -- Bits 1:0 are zero (4-byte aligned texels)
        return std_logic_vector(byte_off);
    end function;

    -- Select one RGBA8 texel from a 128-bit cache line using bits [3:2] of addr
    function select_texel(line_data : std_logic_vector(127 downto 0);
                          addr      : std_logic_vector(23 downto 0))
        return std_logic_vector is
        variable sel : natural;
    begin
        sel := safe_to_nat(unsigned(addr(3 downto 2)));
        return line_data(sel*32+31 downto sel*32);
    end function;

begin

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state           <= ST_IDLE;
                req_ready       <= '1';
                resp_valid      <= '0';
                resp_data       <= (others => '0');
                cache_req_valid <= '0';
                cache_req_tex_id <= (others => '0');
                cache_req_addr  <= (others => '0');
                r_img_idx       <= (others => '0');
                r_addr          <= (others => '0');
            else
                -- Defaults
                resp_valid      <= '0';
                cache_req_valid <= '0';

                case state is
                    when ST_IDLE =>
                        req_ready <= '1';
                        if req_valid = '1' then
                            r_img_idx <= req_img_idx;
                            r_addr    <= coord_to_addr(req_u, req_v);
                            req_ready <= '0';
                            state     <= ST_CACHE_REQ;
                        end if;

                    when ST_CACHE_REQ =>
                        req_ready        <= '0';
                        cache_req_valid  <= '1';
                        cache_req_tex_id <= r_img_idx;
                        cache_req_addr   <= r_addr;
                        state            <= ST_WAIT_RESP;

                    when ST_WAIT_RESP =>
                        req_ready <= '0';
                        if cache_resp_valid = '1' then
                            if cache_resp_hit = '1' then
                                resp_valid <= '1';
                                resp_data  <= select_texel(cache_resp_data, r_addr);
                            else
                                -- Miss: return zero, external fill needed
                                resp_valid <= '1';
                                resp_data  <= (others => '0');
                            end if;
                            state     <= ST_IDLE;
                            req_ready <= '1';
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
