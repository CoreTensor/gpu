-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_scanout_linebuf.vhd
-- Standard: VHDL-2008
-- Triple line buffer with CDC between core_clk (write) and pixel_clk (read).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.safe_numeric_pkg.all;

entity gfx_scanout_linebuf is
    generic (
        MAX_WIDTH : positive := 2048  -- max pixels per line
    );
    port (
        -- Core clock domain (write side)
        core_clk      : in  std_logic;
        core_rst      : in  std_logic;
        wr_line_idx   : in  std_logic_vector(1 downto 0);  -- 0,1,2 triple buffer
        wr_pixel_idx  : in  std_logic_vector(10 downto 0); -- pixel within line
        wr_data       : in  std_logic_vector(31 downto 0);  -- RGBA8
        wr_valid      : in  std_logic;
        wr_done       : in  std_logic;  -- line write complete, ready to swap
        -- Pixel clock domain (read side)
        pixel_clk     : in  std_logic;
        pixel_rst     : in  std_logic;
        rd_pixel_idx  : in  std_logic_vector(10 downto 0);
        rd_data       : out std_logic_vector(31 downto 0);
        rd_line_ready : out std_logic;  -- a line is available for reading
        rd_done       : in  std_logic   -- line read complete, release buffer
    );
end entity gfx_scanout_linebuf;

architecture rtl of gfx_scanout_linebuf is

    -- Line buffer SRAM: 3 separate banks for BRAM inference
    type line_mem_t is array (0 to MAX_WIDTH-1) of std_logic_vector(31 downto 0);
    signal mem0 : line_mem_t := (others => (others => '0'));
    signal mem1 : line_mem_t := (others => (others => '0'));
    signal mem2 : line_mem_t := (others => (others => '0'));

    -- Triple buffer index tracking (core_clk domain)
    signal wr_buf  : unsigned(1 downto 0) := "00"; -- currently writing
    signal rd_buf  : unsigned(1 downto 0) := "01"; -- currently reading
    signal rdy_buf : unsigned(1 downto 0) := "10"; -- ready for display

    -- Handshake: wr_done -> pixel domain (swap request)
    signal wr_swap_toggle   : std_logic := '0';
    signal wr_swap_sync1    : std_logic := '0';
    signal wr_swap_sync2    : std_logic := '0';
    signal wr_swap_prev     : std_logic := '0';

    -- Handshake: rd_done -> core domain (release)
    signal rd_release_toggle : std_logic := '0';
    signal rd_release_sync1  : std_logic := '0';
    signal rd_release_sync2  : std_logic := '0';
    signal rd_release_prev   : std_logic := '0';

    -- 2-FF synchronizer for rdy_buf (core_clk -> pixel_clk)
    signal rdy_buf_sync1 : unsigned(1 downto 0) := "10";
    signal rdy_buf_sync2 : unsigned(1 downto 0) := "10";

    -- State in pixel domain
    signal line_ready_r : std_logic := '0';

    -- Read data register
    signal rd_data_r : std_logic_vector(31 downto 0) := (others => '0');

begin

    rd_data       <= rd_data_r;
    rd_line_ready <= line_ready_r;

    ---------------------------------------------------------------------------
    -- Write side (core_clk domain)
    ---------------------------------------------------------------------------
    process(core_clk)
    begin
        if rising_edge(core_clk) then
            if core_rst = '1' then
                wr_buf           <= "00";
                wr_swap_toggle   <= '0';
                rd_release_sync1 <= '0';
                rd_release_sync2 <= '0';
                rd_release_prev  <= '0';
            else
                -- 2-FF synchronizer for rd_release_toggle
                rd_release_sync1 <= rd_release_toggle;
                rd_release_sync2 <= rd_release_sync1;

                -- Detect release edge (toggle change)
                if rd_release_sync2 /= rd_release_prev then
                    rd_release_prev <= rd_release_sync2;
                    -- rd_buf has been released - it becomes free.
                    -- We just note that a buffer was freed; the wr_buf
                    -- selection happens on wr_done.
                end if;

                -- Write pixel data (explicit bank mux)
                if wr_valid = '1' then
                    case wr_buf is
                        when "00"   => mem0(safe_to_nat(unsigned(wr_pixel_idx))) <= wr_data;
                        when "01"   => mem1(safe_to_nat(unsigned(wr_pixel_idx))) <= wr_data;
                        when others => mem2(safe_to_nat(unsigned(wr_pixel_idx))) <= wr_data;
                    end case;
                end if;

                -- On wr_done: current wr_buf becomes ready, rotate
                if wr_done = '1' then
                    rdy_buf        <= wr_buf;
                    wr_swap_toggle <= not wr_swap_toggle;
                    -- Pick next write buffer (the one that's not rdy or rd)
                    if wr_buf = "00" then
                        wr_buf <= "01";
                    elsif wr_buf = "01" then
                        wr_buf <= "10";
                    else
                        wr_buf <= "00";
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Read side (pixel_clk domain)
    ---------------------------------------------------------------------------
    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if pixel_rst = '1' then
                rd_buf           <= "01";
                rd_data_r        <= (others => '0');
                line_ready_r     <= '0';
                wr_swap_sync1    <= '0';
                wr_swap_sync2    <= '0';
                wr_swap_prev     <= '0';
                rd_release_toggle <= '0';
                rdy_buf_sync1    <= "10";
                rdy_buf_sync2    <= "10";
            else
                -- 2-FF synchronizer for wr_swap_toggle
                wr_swap_sync1 <= wr_swap_toggle;
                wr_swap_sync2 <= wr_swap_sync1;

                -- 2-FF synchronizer for rdy_buf (stable by toggle propagation)
                rdy_buf_sync1 <= rdy_buf;
                rdy_buf_sync2 <= rdy_buf_sync1;

                -- Detect swap edge (new line ready)
                if wr_swap_sync2 /= wr_swap_prev then
                    wr_swap_prev <= wr_swap_sync2;
                    rd_buf       <= rdy_buf_sync2;
                    line_ready_r <= '1';
                end if;

                -- Read pixel from current read buffer (explicit bank mux)
                case rd_buf is
                    when "00"   => rd_data_r <= mem0(safe_to_nat(unsigned(rd_pixel_idx)));
                    when "01"   => rd_data_r <= mem1(safe_to_nat(unsigned(rd_pixel_idx)));
                    when others => rd_data_r <= mem2(safe_to_nat(unsigned(rd_pixel_idx)));
                end case;

                -- On rd_done: release the read buffer
                if rd_done = '1' then
                    line_ready_r      <= '0';
                    rd_release_toggle <= not rd_release_toggle;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
