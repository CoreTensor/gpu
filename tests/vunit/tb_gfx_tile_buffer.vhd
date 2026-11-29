-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tile_buffer.vhd
-- Standard: VHDL-2008
-- Testbench for tile buffer: write/read, clear, double-buffer swap

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;

entity tb_gfx_tile_buffer is
end entity tb_gfx_tile_buffer;

architecture sim of tb_gfx_tile_buffer is

    signal clk         : std_logic := '0';
    signal rst         : std_logic := '1';
    signal buf_sel     : std_logic := '0';
    signal wr_valid    : std_logic := '0';
    signal wr_x        : std_logic_vector(3 downto 0) := (others => '0');
    signal wr_y        : std_logic_vector(3 downto 0) := (others => '0');
    signal wr_color    : std_logic_vector(31 downto 0) := (others => '0');
    signal wr_depth    : std_logic_vector(31 downto 0) := (others => '0');
    signal wr_color_en : std_logic := '0';
    signal wr_depth_en : std_logic := '0';
    signal rd_x        : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_y        : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_color    : std_logic_vector(31 downto 0);
    signal rd_depth    : std_logic_vector(31 downto 0);
    signal clear_start : std_logic := '0';
    signal clear_color : std_logic_vector(31 downto 0) := (others => '0');
    signal clear_depth : std_logic_vector(31 downto 0) := (others => '0');
    signal clear_done  : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_tile_buffer
        port map (
            clk         => clk,
            rst         => rst,
            buf_sel     => buf_sel,
            wr_valid    => wr_valid,
            wr_x        => wr_x,
            wr_y        => wr_y,
            wr_color    => wr_color,
            wr_depth    => wr_depth,
            wr_color_en => wr_color_en,
            wr_depth_en => wr_depth_en,
            rd_x        => rd_x,
            rd_y        => rd_y,
            rd_color    => rd_color,
            rd_depth    => rd_depth,
            clear_start => clear_start,
            clear_color => clear_color,
            clear_depth => clear_depth,
            clear_done  => clear_done
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Write pixel to back buffer, read from front (should be 0)
        -----------------------------------------------------------------
        report "Test 1: Write to back buffer, read front";
        buf_sel     <= '0'; -- A is front, B is back
        wr_valid    <= '1';
        wr_x        <= x"5";
        wr_y        <= x"3";
        wr_color    <= x"AABBCCDD";
        wr_depth    <= x"3F000000";
        wr_color_en <= '1';
        wr_depth_en <= '1';
        wait until rising_edge(clk);
        wr_valid <= '0';

        -- Read from front (A) should be zeros
        rd_x <= x"5";
        rd_y <= x"3";
        wait until rising_edge(clk);
        wait until rising_edge(clk); -- pipeline read
        check(rd_color = x"00000000", "Front buffer should be zero");

        -----------------------------------------------------------------
        -- Test 2: Swap buffers, read written data
        -----------------------------------------------------------------
        report "Test 2: Swap and read written data";
        buf_sel <= '1'; -- B is now front
        rd_x <= x"5";
        rd_y <= x"3";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_color = x"AABBCCDD", "Read color after swap");
        check(rd_depth = x"3F000000", "Read depth after swap");

        -----------------------------------------------------------------
        -- Test 3: Write multiple pixels
        -----------------------------------------------------------------
        report "Test 3: Write multiple pixels";
        buf_sel <= '1'; -- B front, A back
        for px in 0 to 3 loop
            wr_valid    <= '1';
            wr_x        <= std_logic_vector(to_unsigned(px, 4));
            wr_y        <= x"0";
            wr_color    <= std_logic_vector(to_unsigned(px * 16#11111111#, 32));
            wr_depth    <= std_logic_vector(to_unsigned(px * 16#01010101#, 32));
            wr_color_en <= '1';
            wr_depth_en <= '1';
            wait until rising_edge(clk);
        end loop;
        wr_valid <= '0';

        -- Swap to read
        buf_sel <= '0'; -- A front
        for px in 0 to 3 loop
            rd_x <= std_logic_vector(to_unsigned(px, 4));
            rd_y <= x"0";
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            check(rd_color = std_logic_vector(to_unsigned(px * 16#11111111#, 32)),
                  "Multi-write color pixel " & integer'image(px));
        end loop;

        -----------------------------------------------------------------
        -- Test 4: Clear operation
        -----------------------------------------------------------------
        report "Test 4: Clear operation";
        buf_sel     <= '0'; -- A is front, clear B (back)
        clear_color <= x"FF0000FF"; -- red opaque
        clear_depth <= x"3F800000"; -- 1.0
        clear_start <= '1';
        wait until rising_edge(clk);
        clear_start <= '0';

        -- Wait for clear to complete
        for cyc in 0 to 300 loop
            wait until rising_edge(clk);
            if clear_done = '1' then
                exit;
            end if;
            check(cyc < 300, "Clear timeout");
        end loop;

        -- Swap and verify all pixels are cleared
        buf_sel <= '1'; -- B front
        for py in 0 to 15 loop
            for px in 0 to 15 loop
                rd_x <= std_logic_vector(to_unsigned(px, 4));
                rd_y <= std_logic_vector(to_unsigned(py, 4));
                wait until rising_edge(clk);
                wait until rising_edge(clk);
                check(rd_color = x"FF0000FF",
                      "Clear color at (" & integer'image(px) & "," & integer'image(py) & ")");
                check(rd_depth = x"3F800000",
                      "Clear depth at (" & integer'image(px) & "," & integer'image(py) & ")");
            end loop;
        end loop;

        -----------------------------------------------------------------
        -- Test 5: Selective write (color only, depth only)
        -----------------------------------------------------------------
        report "Test 5: Selective write enables";
        buf_sel <= '1'; -- B front, A back
        -- Write color only
        wr_valid    <= '1';
        wr_x        <= x"0";
        wr_y        <= x"0";
        wr_color    <= x"12345678";
        wr_depth    <= x"DEADBEEF";
        wr_color_en <= '1';
        wr_depth_en <= '0';
        wait until rising_edge(clk);
        wr_valid <= '0';

        buf_sel <= '0'; -- swap to A front
        rd_x <= x"0";
        rd_y <= x"0";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_color = x"12345678", "Color-only write color");
        check(rd_depth /= x"DEADBEEF", "Depth should not be written");

        -----------------------------------------------------------------
        report "=== ALL GFX_TILE_BUFFER TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
