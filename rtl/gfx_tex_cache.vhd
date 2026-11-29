-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_tex_cache.vhd
-- Standard: VHDL-2008
-- Per-SM direct-mapped texture cache.
-- 256 lines x 16 bytes = 4KB.
-- Tag: texture_id(7:0) + block_addr(11:0) = 20 bits.
-- On hit: return data in 1 cycle.
-- On miss: assert miss flag (external fill via DMA).
-- Fill port: write tag+data for a cache line.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.safe_numeric_pkg.all;

entity gfx_tex_cache is
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;

        -- Lookup request
        req_valid      : in  std_logic;
        req_tex_id     : in  std_logic_vector(7 downto 0);
        req_addr       : in  std_logic_vector(23 downto 0);
        req_ready      : out std_logic;

        -- Lookup response (1-cycle latency on hit)
        resp_valid     : out std_logic;
        resp_data      : out std_logic_vector(127 downto 0);
        resp_hit       : out std_logic;

        -- Fill port (write a cache line)
        fill_valid     : in  std_logic;
        fill_tex_id    : in  std_logic_vector(7 downto 0);
        fill_addr      : in  std_logic_vector(23 downto 0);
        fill_data      : in  std_logic_vector(127 downto 0)
    );
end entity gfx_tex_cache;

architecture rtl of gfx_tex_cache is

    constant NUM_LINES    : positive := 256;
    constant TAG_BITS     : positive := 20; -- tex_id(8) + block_addr(12)
    constant LINE_BYTES   : positive := 16;

    -- Cache line index is bits [11:4] of the address (256 lines, 16-byte aligned)
    -- Tag is tex_id(7:0) & addr(23:12)

    type data_mem_t is array (0 to NUM_LINES - 1) of std_logic_vector(127 downto 0);
    type tag_mem_t  is array (0 to NUM_LINES - 1) of std_logic_vector(TAG_BITS - 1 downto 0);
    type valid_mem_t is array (0 to NUM_LINES - 1) of std_logic;

    signal data_mem  : data_mem_t  := (others => (others => '0'));
    signal tag_mem   : tag_mem_t   := (others => (others => '0'));
    signal valid_mem : valid_mem_t := (others => '0');

    -- Pipeline registers for lookup
    signal lookup_pending : std_logic := '0';
    signal lookup_tag     : std_logic_vector(TAG_BITS - 1 downto 0) := (others => '0');
    signal lookup_index   : unsigned(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Extract cache line index from address: bits [11:4]
    ---------------------------------------------------------------------------
    function line_index(addr : std_logic_vector(23 downto 0))
        return unsigned is
    begin
        return unsigned(addr(11 downto 4));
    end function;

    ---------------------------------------------------------------------------
    -- Build tag from tex_id and address: tex_id(7:0) & addr(23:12)
    ---------------------------------------------------------------------------
    function build_tag(tex_id : std_logic_vector(7 downto 0);
                       addr   : std_logic_vector(23 downto 0))
        return std_logic_vector is
    begin
        return tex_id & addr(23 downto 12);
    end function;

begin

    -- Always ready for new requests (single-cycle lookup)
    req_ready <= '1';

    -- Fill port: write tag + data
    process(clk)
        variable idx : unsigned(7 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                valid_mem <= (others => '0');
            else
                if fill_valid = '1' then
                    idx := line_index(fill_addr);
                    data_mem(safe_to_nat(idx))  <= fill_data;
                    tag_mem(safe_to_nat(idx))   <= build_tag(fill_tex_id, fill_addr);
                    valid_mem(safe_to_nat(idx)) <= '1';
                end if;
            end if;
        end if;
    end process;

    -- Lookup pipeline: register request, produce response next cycle
    process(clk)
        variable idx     : unsigned(7 downto 0);
        variable req_tag : std_logic_vector(TAG_BITS - 1 downto 0);
        variable hit     : std_logic;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                resp_valid     <= '0';
                resp_hit       <= '0';
                resp_data      <= (others => '0');
                lookup_pending <= '0';
            else
                -- Default: no response
                resp_valid <= '0';
                resp_hit   <= '0';

                -- Unconditional sync read for BRAM inference
                resp_data <= data_mem(safe_to_nat(lookup_index));

                if lookup_pending = '1' then
                    -- Check tag match
                    if valid_mem(safe_to_nat(lookup_index)) = '1' and
                       tag_mem(safe_to_nat(lookup_index)) = lookup_tag then
                        hit := '1';
                    else
                        hit := '0';
                    end if;

                    resp_valid <= '1';
                    resp_hit   <= hit;
                    if hit = '0' then
                        resp_data <= (others => '0');
                    end if;
                end if;

                -- Register incoming request
                if req_valid = '1' then
                    lookup_pending <= '1';
                    lookup_index   <= line_index(req_addr);
                    lookup_tag     <= build_tag(req_tex_id, req_addr);
                else
                    lookup_pending <= '0';
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
