-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_crc_pixel_sink.vhd
-- Standard: VHDL-2008
-- CRC32 (Ethernet polynomial 0x04C11DB7) over vid_pixel stream.
-- Updates CRC on every vid_active='1' cycle (one 32-bit pixel per clock).
-- Latches frame_crc + pixel_count on vsync falling edge, pulses frame_done.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gpu_crc_pixel_sink is
    port (
        pixel_clk    : in  std_logic;
        pixel_rst    : in  std_logic;

        -- Video input (active-high signals)
        vid_hsync    : in  std_logic;
        vid_vsync    : in  std_logic;
        vid_active   : in  std_logic;
        vid_pixel    : in  std_logic_vector(31 downto 0);

        -- CRC output (latched per frame)
        frame_crc    : out std_logic_vector(31 downto 0);
        frame_done   : out std_logic;
        pixel_count  : out std_logic_vector(15 downto 0)
    );
end entity gpu_crc_pixel_sink;

architecture rtl of gpu_crc_pixel_sink is

    -- Running CRC and pixel counter (reset each frame)
    signal crc_r    : std_logic_vector(31 downto 0) := x"FFFFFFFF";
    signal pix_cnt  : unsigned(15 downto 0) := (others => '0');

    -- Previous vsync for edge detection
    signal vsync_d  : std_logic := '0';

    -- CRC32: process one bit at a time (xor-shift with polynomial)
    function crc32_byte(crc : std_logic_vector(31 downto 0);
                        d   : std_logic_vector(7 downto 0))
        return std_logic_vector
    is
        variable c : std_logic_vector(31 downto 0) := crc;
    begin
        for i in 0 to 7 loop
            if (c(31) xor d(7 - i)) = '1' then
                c := (c(30 downto 0) & '0') xor x"04C11DB7";
            else
                c := c(30 downto 0) & '0';
            end if;
        end loop;
        return c;
    end function;

    -- CRC32 over a full 32-bit word (4 bytes, MSB-first)
    function crc32_word(crc : std_logic_vector(31 downto 0);
                        w   : std_logic_vector(31 downto 0))
        return std_logic_vector
    is
        variable c : std_logic_vector(31 downto 0);
    begin
        c := crc32_byte(crc, w(31 downto 24));
        c := crc32_byte(c,   w(23 downto 16));
        c := crc32_byte(c,   w(15 downto 8));
        c := crc32_byte(c,   w(7 downto 0));
        return c;
    end function;

begin

    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if pixel_rst = '1' then
                crc_r      <= x"FFFFFFFF";
                pix_cnt    <= (others => '0');
                vsync_d    <= '0';
                frame_crc  <= (others => '0');
                frame_done <= '0';
                pixel_count<= (others => '0');
            else
                frame_done <= '0';
                vsync_d    <= vid_vsync;

                -- Update CRC on active pixels
                if vid_active = '1' then
                    crc_r   <= crc32_word(crc_r, vid_pixel);
                    pix_cnt <= pix_cnt + 1;
                end if;

                -- Vsync falling edge: latch results, reset for next frame
                if vsync_d = '1' and vid_vsync = '0' then
                    frame_crc   <= not crc_r;  -- Final XOR (Ethernet convention)
                    pixel_count <= std_logic_vector(pix_cnt);
                    frame_done  <= '1';
                    crc_r       <= x"FFFFFFFF";
                    pix_cnt     <= (others => '0');
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
