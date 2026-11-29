-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tile_binner.vhd
-- Standard: VHDL-2008
-- Testbench for tile binner: clear, binning, read-back, multi-triangle

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_tile_binner is
end entity tb_gfx_tile_binner;

architecture sim of tb_gfx_tile_binner is

    signal clk            : std_logic := '0';
    signal rst            : std_logic := '1';
    signal in_setup       : tri_setup_t := TRI_SETUP_INIT;
    signal in_valid       : std_logic := '0';
    signal in_ready       : std_logic;
    signal screen_w       : std_logic_vector(15 downto 0) := x"0080"; -- 128 px
    signal screen_h       : std_logic_vector(15 downto 0) := x"0080"; -- 128 px
    signal bin_rd_tile_x  : std_logic_vector(15 downto 0) := (others => '0');
    signal bin_rd_tile_y  : std_logic_vector(15 downto 0) := (others => '0');
    signal bin_rd_valid   : std_logic;
    signal bin_rd_data    : std_logic_vector(15 downto 0);
    signal bin_rd_count   : std_logic_vector(5 downto 0);
    signal clear          : std_logic := '0';
    signal done           : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Helper: build tri_setup with given bbox and tri_id
    function make_setup(x0, y0, x1, y1 : natural;
                        tid : std_logic_vector(15 downto 0))
        return tri_setup_t is
        variable s : tri_setup_t;
    begin
        s := TRI_SETUP_INIT;
        s.valid   := '1';
        s.tri_id  := tid;
        s.bbox_x0 := std_logic_vector(to_unsigned(x0, 16));
        s.bbox_y0 := std_logic_vector(to_unsigned(y0, 16));
        s.bbox_x1 := std_logic_vector(to_unsigned(x1, 16));
        s.bbox_y1 := std_logic_vector(to_unsigned(y1, 16));
        -- Edge equations and area don't matter for binning
        s.area    := x"00010000"; -- 1.0 in 16.16 (non-zero)
        s.z0      := x"3F000000"; -- 0.5
        s.z1      := x"3F000000";
        s.z2      := x"3F000000";
        return s;
    end function;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_tile_binner
        port map (
            clk           => clk,
            rst           => rst,
            in_setup      => in_setup,
            in_valid      => in_valid,
            in_ready      => in_ready,
            screen_w      => screen_w,
            screen_h      => screen_h,
            bin_rd_tile_x => bin_rd_tile_x,
            bin_rd_tile_y => bin_rd_tile_y,
            bin_rd_valid  => bin_rd_valid,
            bin_rd_data   => bin_rd_data,
            bin_rd_count  => bin_rd_count,
            clear         => clear,
            done          => done
        );

    stim : process
        variable saw_done : boolean;
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Clear all bins, verify counts are zero
        -----------------------------------------------------------------
        report "Test 1: Clear bins and verify zero counts";
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        -- Wait for clear to finish (64 tiles, 1/cycle)
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
        end loop;

        -- Read tile (0,0) - should have count 0
        bin_rd_tile_x <= x"0000";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        -- Registered output: read appears next cycle
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T1a: tile(0,0) count should be 0");

        -- Read tile (1,0)
        bin_rd_tile_x <= x"0001";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T1b: tile(1,0) count should be 0");

        -----------------------------------------------------------------
        -- Test 2: Submit triangle spanning tiles (0,0) and (1,0)
        --   BBox: pixels (4,4) to (20,10)
        --   Tile (0,0) covers pixels 0-15, tile (1,0) covers pixels 16-31
        --   So tile_x0 = 4/16 = 0, tile_x1 = 20/16 = 1
        --   tile_y0 = 4/16 = 0, tile_y1 = 10/16 = 0
        --   => tiles (0,0) and (1,0) overlap
        -----------------------------------------------------------------
        report "Test 2: Triangle spanning tiles (0,0) and (1,0)";
        wait until rising_edge(clk);
        in_setup <= make_setup(4, 4, 20, 10, x"00AA");
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        -- Wait for done
        saw_done := false;
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 100, "T2: timeout waiting for done");
        end loop;
        check(saw_done, "T2: done never seen");

        -- Read tile (0,0) -> should have 1 entry, tri_id = 0x00AA
        bin_rd_tile_x <= x"0000";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000001", "T2a: tile(0,0) count should be 1");
        check(bin_rd_data = x"00AA", "T2a: tile(0,0) tri_id should be 0x00AA");

        -- Read tile (1,0) -> should also have 1 entry
        bin_rd_tile_x <= x"0001";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000001", "T2b: tile(1,0) count should be 1");
        check(bin_rd_data = x"00AA", "T2b: tile(1,0) tri_id should be 0x00AA");

        -- Read tile (2,0) -> should have 0 entries (not overlapping)
        bin_rd_tile_x <= x"0002";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T2c: tile(2,0) count should be 0");

        -----------------------------------------------------------------
        -- Test 3: Submit second triangle, verify counts increment
        --   BBox: pixels (0,0) to (10,10) -> only tile (0,0)
        --   tri_id = 0x00BB
        -----------------------------------------------------------------
        report "Test 3: Second triangle, count increments";
        wait until rising_edge(clk);
        in_setup <= make_setup(0, 0, 10, 10, x"00BB");
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        saw_done := false;
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 100, "T3: timeout waiting for done");
        end loop;
        check(saw_done, "T3: done never seen");

        -- Read tile (0,0) -> should now have 2 entries
        bin_rd_tile_x <= x"0000";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000010", "T3a: tile(0,0) count should be 2");
        -- Last-written tri_id should be 0x00BB (most recent)
        check(bin_rd_data = x"00BB", "T3a: tile(0,0) last tri_id = 0x00BB");

        -- Tile (1,0) still has 1 entry from triangle 1 only
        bin_rd_tile_x <= x"0001";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000001", "T3b: tile(1,0) count still 1");

        -----------------------------------------------------------------
        -- Test 4: Clear resets all bins
        -----------------------------------------------------------------
        report "Test 4: Clear resets all bins";
        wait until rising_edge(clk);
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify tile (0,0) count is 0
        bin_rd_tile_x <= x"0000";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T4a: tile(0,0) count reset to 0");

        -- Verify tile (1,0) count is 0
        bin_rd_tile_x <= x"0001";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T4b: tile(1,0) count reset to 0");

        -----------------------------------------------------------------
        -- Test 5: Triangle spanning multiple tiles in both X and Y
        --   BBox: pixels (0,0) to (33,33)
        --   tile_x0=0, tile_x1=2, tile_y0=0, tile_y1=2
        --   => 3x3 = 9 tiles should be written
        -----------------------------------------------------------------
        report "Test 5: Triangle spanning 3x3 tiles";
        wait until rising_edge(clk);
        in_setup <= make_setup(0, 0, 33, 33, x"00CC");
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';

        saw_done := false;
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
            check(cyc < 100, "T5: timeout waiting for done");
        end loop;
        check(saw_done, "T5: done never seen");

        -- Read a few tiles in the 3x3 grid
        -- tile (0,0)
        bin_rd_tile_x <= x"0000";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000001", "T5a: tile(0,0) count=1");
        check(bin_rd_data = x"00CC", "T5a: tile(0,0) tri_id=0x00CC");

        -- tile (2,2) - corner of the 3x3 grid
        bin_rd_tile_x <= x"0002";
        bin_rd_tile_y <= x"0002";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000001", "T5b: tile(2,2) count=1");

        -- tile (3,0) - outside bbox
        bin_rd_tile_x <= x"0003";
        bin_rd_tile_y <= x"0000";
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(bin_rd_count = "000000", "T5c: tile(3,0) count=0 (outside bbox)");

        -----------------------------------------------------------------
        -- Test 6: Ready/valid handshake - DUT not ready when busy
        -----------------------------------------------------------------
        report "Test 6: in_ready deasserts when busy";
        wait until rising_edge(clk);
        -- Clear first
        clear <= '1';
        wait until rising_edge(clk);
        clear <= '0';
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
        end loop;

        -- Submit a triangle, verify in_ready goes low during processing
        in_setup <= make_setup(0, 0, 20, 20, x"00DD");
        in_valid <= '1';
        wait until rising_edge(clk);
        in_valid <= '0';
        -- On next cycle DUT should be in BIN_CALC -> not idle -> in_ready='0'
        wait until rising_edge(clk);
        check(in_ready = '0', "T6: in_ready should be 0 while binning");

        -- Wait for done
        for cyc in 0 to 100 loop
            wait until rising_edge(clk);
            if done = '1' then
                exit;
            end if;
            check(cyc < 100, "T6: timeout");
        end loop;

        -- After done, in_ready should return to '1'
        wait until rising_edge(clk);
        check(in_ready = '1', "T6: in_ready should be 1 after done");

        -----------------------------------------------------------------
        report "=== ALL GFX_TILE_BINNER TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
