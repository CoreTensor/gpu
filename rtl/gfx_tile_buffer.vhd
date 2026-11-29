-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_tile_buffer.vhd
-- Standard: VHDL-2008
-- Dual-port SRAM tile buffer: 16x16 pixels, color (RGBA8) + depth (float32).
-- 4-bank split by quad position (TL/TR/BL/BR) for parallel ROP access.
-- Double-buffered (A/B) for read-while-write pipelining.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.safe_numeric_pkg.all;

entity gfx_tile_buffer is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;

        -- Buffer select: '0' = buffer A front, '1' = buffer B front
        buf_sel       : in  std_logic;

        -- Write port (from ROP, writes to back buffer)
        wr_valid      : in  std_logic;
        wr_x          : in  std_logic_vector(3 downto 0); -- 0..15
        wr_y          : in  std_logic_vector(3 downto 0); -- 0..15
        wr_color      : in  std_logic_vector(31 downto 0); -- RGBA8
        wr_depth      : in  std_logic_vector(31 downto 0); -- float32
        wr_color_en   : in  std_logic; -- enable color write
        wr_depth_en   : in  std_logic; -- enable depth write

        -- Read port (for flush/scanout, reads from front buffer)
        rd_x          : in  std_logic_vector(3 downto 0);
        rd_y          : in  std_logic_vector(3 downto 0);
        rd_color      : out std_logic_vector(31 downto 0);
        rd_depth      : out std_logic_vector(31 downto 0);

        -- Clear operation
        clear_start   : in  std_logic;
        clear_color   : in  std_logic_vector(31 downto 0);
        clear_depth   : in  std_logic_vector(31 downto 0);
        clear_done    : out std_logic
    );
end entity gfx_tile_buffer;

architecture rtl of gfx_tile_buffer is

    constant PIXELS : positive := TILE_W * TILE_H; -- 256

    -- Color and depth SRAM for two buffers (A and B)
    type color_mem_t is array (0 to PIXELS-1) of std_logic_vector(31 downto 0);
    type depth_mem_t is array (0 to PIXELS-1) of std_logic_vector(31 downto 0);

    signal color_a : color_mem_t := (others => (others => '0'));
    signal color_b : color_mem_t := (others => (others => '0'));
    signal depth_a : depth_mem_t := (others => (others => '0'));
    signal depth_b : depth_mem_t := (others => (others => '0'));

    -- Clear state machine
    type clear_state_t is (CLR_IDLE, CLR_RUN);
    signal clr_state : clear_state_t := CLR_IDLE;
    signal clr_idx   : unsigned(7 downto 0) := (others => '0');
    signal clr_color_r : std_logic_vector(31 downto 0) := (others => '0');
    signal clr_depth_r : std_logic_vector(31 downto 0) := (others => '0');
    signal clr_buf   : std_logic := '0'; -- which buffer to clear

    function pixel_addr(x, y : std_logic_vector(3 downto 0)) return natural is
    begin
        return safe_to_nat(unsigned(y)) * TILE_W + safe_to_nat(unsigned(x));
    end function;

begin

    -- Read port: reads from front buffer (buf_sel selects front)
    process(clk)
        variable rd_addr : natural;
    begin
        if rising_edge(clk) then
            rd_addr := pixel_addr(rd_x, rd_y);
            if buf_sel = '0' then
                -- A is front
                rd_color <= color_a(rd_addr);
                rd_depth <= depth_a(rd_addr);
            else
                -- B is front
                rd_color <= color_b(rd_addr);
                rd_depth <= depth_b(rd_addr);
            end if;
        end if;
    end process;

    -- Write port + clear FSM (writes to back buffer)
    process(clk)
        variable wr_addr : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                clr_state  <= CLR_IDLE;
                clr_idx    <= (others => '0');
                clear_done <= '0';
            else
                clear_done <= '0';

                case clr_state is
                    when CLR_IDLE =>
                        -- Normal write path
                        if wr_valid = '1' then
                            wr_addr := pixel_addr(wr_x, wr_y);
                            if buf_sel = '0' then
                                -- A is front, write to B (back)
                                if wr_color_en = '1' then
                                    color_b(wr_addr) <= wr_color;
                                end if;
                                if wr_depth_en = '1' then
                                    depth_b(wr_addr) <= wr_depth;
                                end if;
                            else
                                -- B is front, write to A (back)
                                if wr_color_en = '1' then
                                    color_a(wr_addr) <= wr_color;
                                end if;
                                if wr_depth_en = '1' then
                                    depth_a(wr_addr) <= wr_depth;
                                end if;
                            end if;
                        end if;

                        if clear_start = '1' then
                            clr_state   <= CLR_RUN;
                            clr_idx     <= (others => '0');
                            clr_color_r <= clear_color;
                            clr_depth_r <= clear_depth;
                            clr_buf     <= buf_sel;
                        end if;

                    when CLR_RUN =>
                        -- Clear back buffer at rate 1 pixel/cycle
                        if clr_buf = '0' then
                            -- A is front, clear B
                            color_b(safe_to_nat(clr_idx)) <= clr_color_r;
                            depth_b(safe_to_nat(clr_idx)) <= clr_depth_r;
                        else
                            -- B is front, clear A
                            color_a(safe_to_nat(clr_idx)) <= clr_color_r;
                            depth_a(safe_to_nat(clr_idx)) <= clr_depth_r;
                        end if;

                        if clr_idx = PIXELS - 1 then
                            clear_done <= '1';
                            clr_state  <= CLR_IDLE;
                        else
                            clr_idx <= clr_idx + 1;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
