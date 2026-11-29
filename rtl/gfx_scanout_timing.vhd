-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_scanout_timing.vhd
-- Standard: VHDL-2008
-- Programmable hsync/vsync timing generator driven by pixel_clk.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gfx_scanout_timing is
    port (
        pixel_clk     : in  std_logic;
        rst           : in  std_logic;
        -- Timing parameters (programmed from core_clk domain, assume stable)
        h_active      : in  std_logic_vector(15 downto 0);
        h_front_porch : in  std_logic_vector(15 downto 0);
        h_sync_width  : in  std_logic_vector(15 downto 0);
        h_back_porch  : in  std_logic_vector(15 downto 0);
        v_active      : in  std_logic_vector(15 downto 0);
        v_front_porch : in  std_logic_vector(15 downto 0);
        v_sync_width  : in  std_logic_vector(15 downto 0);
        v_back_porch  : in  std_logic_vector(15 downto 0);
        -- Outputs
        hsync         : out std_logic;
        vsync         : out std_logic;
        active        : out std_logic;  -- in active display area
        pixel_x       : out std_logic_vector(15 downto 0);
        pixel_y       : out std_logic_vector(15 downto 0);
        frame_start   : out std_logic   -- pulse at start of each frame
    );
end entity gfx_scanout_timing;

architecture rtl of gfx_scanout_timing is

    signal h_ctr : unsigned(15 downto 0) := (others => '0');
    signal v_ctr : unsigned(15 downto 0) := (others => '0');

    signal h_total : unsigned(15 downto 0);
    signal v_total : unsigned(15 downto 0);

    signal h_sync_start : unsigned(15 downto 0);
    signal h_sync_end   : unsigned(15 downto 0);
    signal v_sync_start : unsigned(15 downto 0);
    signal v_sync_end   : unsigned(15 downto 0);

begin

    -- Compute derived totals combinationally
    h_total      <= unsigned(h_active) + unsigned(h_front_porch) +
                    unsigned(h_sync_width) + unsigned(h_back_porch);
    v_total      <= unsigned(v_active) + unsigned(v_front_porch) +
                    unsigned(v_sync_width) + unsigned(v_back_porch);

    h_sync_start <= unsigned(h_active) + unsigned(h_front_porch);
    h_sync_end   <= unsigned(h_active) + unsigned(h_front_porch) +
                    unsigned(h_sync_width);

    v_sync_start <= unsigned(v_active) + unsigned(v_front_porch);
    v_sync_end   <= unsigned(v_active) + unsigned(v_front_porch) +
                    unsigned(v_sync_width);

    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if rst = '1' then
                h_ctr       <= (others => '0');
                v_ctr       <= (others => '0');
                hsync       <= '0';
                vsync       <= '0';
                active      <= '0';
                pixel_x     <= (others => '0');
                pixel_y     <= (others => '0');
                frame_start <= '0';
            else
                -- Default: no frame_start pulse
                frame_start <= '0';

                -- Advance h counter
                if h_ctr = h_total - 1 then
                    h_ctr <= (others => '0');
                    -- Advance v counter at end of each line
                    if v_ctr = v_total - 1 then
                        v_ctr <= (others => '0');
                    else
                        v_ctr <= v_ctr + 1;
                    end if;
                else
                    h_ctr <= h_ctr + 1;
                end if;

                -- Frame start pulse
                if h_ctr = 0 and v_ctr = 0 then
                    frame_start <= '1';
                end if;

                -- Hsync: active during [h_sync_start, h_sync_end)
                if h_ctr >= h_sync_start and h_ctr < h_sync_end then
                    hsync <= '1';
                else
                    hsync <= '0';
                end if;

                -- Vsync: active during [v_sync_start, v_sync_end)
                if v_ctr >= v_sync_start and v_ctr < v_sync_end then
                    vsync <= '1';
                else
                    vsync <= '0';
                end if;

                -- Active display area
                if h_ctr < unsigned(h_active) and v_ctr < unsigned(v_active) then
                    active  <= '1';
                    pixel_x <= std_logic_vector(h_ctr);
                    pixel_y <= std_logic_vector(v_ctr);
                else
                    active  <= '0';
                    pixel_x <= (others => '0');
                    pixel_y <= (others => '0');
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
