-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tile_ctrl.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_tile_ctrl: start, verify clear, processing, flush, all_done.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;

entity tb_gfx_tile_ctrl is
end entity tb_gfx_tile_ctrl;

architecture sim of tb_gfx_tile_ctrl is

    signal clk         : std_logic := '0';
    signal rst         : std_logic := '1';
    signal start       : std_logic := '0';
    signal rp_desc     : renderpass_desc_t := RENDERPASS_DESC_INIT;
    signal tile_x      : std_logic_vector(15 downto 0);
    signal tile_y      : std_logic_vector(15 downto 0);
    signal clear_start : std_logic;
    signal clear_done  : std_logic := '0';
    signal flush_start : std_logic;
    signal flush_done  : std_logic := '0';
    signal buf_sel     : std_logic;
    signal processing  : std_logic;
    signal all_done    : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Helper: drive one tile through its lifecycle.
    -- Waits for clear_start, acks clear_done, waits for flush_start,
    -- acks flush_done. Returns when tile completes.
    procedure drive_tile(signal clk_sig       : in  std_logic;
                         signal clear_start_s : in  std_logic;
                         signal clear_done_s  : out std_logic;
                         signal flush_start_s : in  std_logic;
                         signal flush_done_s  : out std_logic;
                         label_str            : string) is
    begin
        -- Wait for clear_start
        for cyc in 0 to 20 loop
            if clear_start_s = '1' then
                exit;
            end if;
            wait until rising_edge(clk_sig);
            assert cyc < 20 report "FAIL: " & label_str & " clear_start timeout" severity failure;
        end loop;

        -- Ack clear
        clear_done_s <= '1';
        wait until rising_edge(clk_sig);
        clear_done_s <= '0';

        -- Wait for flush_start
        for cyc in 0 to 20 loop
            wait until rising_edge(clk_sig);
            if flush_start_s = '1' then
                exit;
            end if;
            assert cyc < 20 report "FAIL: " & label_str & " flush_start timeout" severity failure;
        end loop;

        -- Ack flush
        flush_done_s <= '1';
        wait until rising_edge(clk_sig);
        flush_done_s <= '0';
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_tile_ctrl
        port map (
            clk         => clk,
            rst         => rst,
            start       => start,
            rp_desc     => rp_desc,
            tile_x      => tile_x,
            tile_y      => tile_y,
            clear_start => clear_start,
            clear_done  => clear_done,
            flush_start => flush_start,
            flush_done  => flush_done,
            buf_sel     => buf_sel,
            processing  => processing,
            all_done    => all_done
        );

    stim : process
        variable saw_all_done : boolean;
        variable buf_before   : std_logic;
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Single tile (16x16 viewport = 1 tile)
        -----------------------------------------------------------------
        report "Test 1: Single tile 16x16";
        rp_desc.width  <= std_logic_vector(to_unsigned(16, 16));
        rp_desc.height <= std_logic_vector(to_unsigned(16, 16));
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- Wait for clear_start
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if clear_start = '1' then
                exit;
            end if;
            check(cyc < 10, "T1: clear_start timeout");
        end loop;

        -- Ack clear
        clear_done <= '1';
        wait until rising_edge(clk);
        clear_done <= '0';

        -- Should enter processing
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if processing = '1' then
                exit;
            end if;
            check(cyc < 10, "T1: processing timeout");
        end loop;
        check(processing = '1', "T1: processing asserted");
        check(tile_x = x"0000", "T1: tile_x = 0");
        check(tile_y = x"0000", "T1: tile_y = 0");

        -- Wait for flush_start
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if flush_start = '1' then
                exit;
            end if;
            check(cyc < 10, "T1: flush_start timeout");
        end loop;

        -- Ack flush
        flush_done <= '1';
        wait until rising_edge(clk);
        flush_done <= '0';

        -- Should complete (single tile) - wait a few cycles for all_done
        saw_all_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if all_done = '1' then
                saw_all_done := true;
                exit;
            end if;
        end loop;
        check(saw_all_done, "T1: all_done asserted");

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 2: 2x1 tiles (32x16 viewport)
        -----------------------------------------------------------------
        report "Test 2: 2x1 tiles (32x16)";
        rp_desc.width  <= std_logic_vector(to_unsigned(32, 16));
        rp_desc.height <= std_logic_vector(to_unsigned(16, 16));
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- Tile 0
        drive_tile(clk, clear_start, clear_done, flush_start, flush_done, "T2 tile0");

        -- Verify tile 0 position (check after flush completes)
        -- Note: tile_x/y is the registered value for the tile just processed

        -- Tile 1 - wait one cycle for TC_NEXT to fire clear_start
        wait until rising_edge(clk);
        drive_tile(clk, clear_start, clear_done, flush_start, flush_done, "T2 tile1");

        -- Wait for all_done
        saw_all_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if all_done = '1' then
                saw_all_done := true;
                exit;
            end if;
        end loop;
        check(saw_all_done, "T2: all_done after 2 tiles");

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 3: 2x2 tiles (32x32 viewport)
        -----------------------------------------------------------------
        report "Test 3: 2x2 tiles (32x32)";
        rp_desc.width  <= std_logic_vector(to_unsigned(32, 16));
        rp_desc.height <= std_logic_vector(to_unsigned(32, 16));
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- 4 tiles: (0,0), (1,0), (0,1), (1,1)
        for ti in 0 to 3 loop
            if ti > 0 then
                wait until rising_edge(clk); -- TC_NEXT -> TC_CLEAR transition
            end if;
            drive_tile(clk, clear_start, clear_done, flush_start, flush_done,
                       "T3 tile" & integer'image(ti));
        end loop;

        saw_all_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if all_done = '1' then
                saw_all_done := true;
                exit;
            end if;
        end loop;
        check(saw_all_done, "T3: all_done after 4 tiles");

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 4: Non-aligned viewport (17x17 -> ceil(17/16)=2 per axis = 4 tiles)
        -----------------------------------------------------------------
        report "Test 4: Non-aligned 17x17 -> 2x2 tiles";
        rp_desc.width  <= std_logic_vector(to_unsigned(17, 16));
        rp_desc.height <= std_logic_vector(to_unsigned(17, 16));
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        for ti in 0 to 3 loop
            if ti > 0 then
                wait until rising_edge(clk);
            end if;
            drive_tile(clk, clear_start, clear_done, flush_start, flush_done,
                       "T4 tile" & integer'image(ti));
        end loop;

        saw_all_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if all_done = '1' then
                saw_all_done := true;
                exit;
            end if;
        end loop;
        check(saw_all_done, "T4: all_done for 17x17 viewport");

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 5: Verify buf_sel toggles per tile (2-tile pass)
        -----------------------------------------------------------------
        report "Test 5: buf_sel toggles";
        rp_desc.width  <= std_logic_vector(to_unsigned(32, 16));
        rp_desc.height <= std_logic_vector(to_unsigned(16, 16));
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        buf_before := buf_sel;

        -- Process tile 0
        drive_tile(clk, clear_start, clear_done, flush_start, flush_done, "T5 tile0");
        -- After tile 0, TC_NEXT toggles buf_sel
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(buf_sel /= buf_before, "T5: buf_sel toggled after tile 0");

        buf_before := buf_sel;

        -- Process tile 1
        drive_tile(clk, clear_start, clear_done, flush_start, flush_done, "T5 tile1");

        saw_all_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if all_done = '1' then
                saw_all_done := true;
                exit;
            end if;
        end loop;
        check(saw_all_done, "T5: all_done");

        -----------------------------------------------------------------
        report "=== ALL GFX_TILE_CTRL TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
