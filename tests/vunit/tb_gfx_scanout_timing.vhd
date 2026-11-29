-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_scanout_timing.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_scanout_timing: verify hsync/vsync/active/pixel_x/pixel_y/frame_start.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_gfx_scanout_timing is
end entity tb_gfx_scanout_timing;

architecture sim of tb_gfx_scanout_timing is

    signal pixel_clk     : std_logic := '0';
    signal rst           : std_logic := '1';

    -- Timing params: tiny display
    -- h: active=8, fp=2, sync=2, bp=2 -> h_total=14
    -- v: active=4, fp=1, sync=1, bp=1 -> v_total=7
    signal h_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(8, 16));
    signal h_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal h_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal h_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal v_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(4, 16));
    signal v_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));

    signal hsync         : std_logic;
    signal vsync         : std_logic;
    signal active        : std_logic;
    signal pixel_x       : std_logic_vector(15 downto 0);
    signal pixel_y       : std_logic_vector(15 downto 0);
    signal frame_start   : std_logic;

    constant H_TOTAL : natural := 14;
    constant V_TOTAL : natural := 7;
    constant FRAME_CLKS : natural := H_TOTAL * V_TOTAL;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    pixel_clk <= not pixel_clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_scanout_timing
        port map (
            pixel_clk     => pixel_clk,
            rst           => rst,
            h_active      => h_active,
            h_front_porch => h_front_porch,
            h_sync_width  => h_sync_width,
            h_back_porch  => h_back_porch,
            v_active      => v_active,
            v_front_porch => v_front_porch,
            v_sync_width  => v_sync_width,
            v_back_porch  => v_back_porch,
            hsync         => hsync,
            vsync         => vsync,
            active        => active,
            pixel_x       => pixel_x,
            pixel_y       => pixel_y,
            frame_start   => frame_start
        );

    stim : process
        variable active_count : natural;
        variable hsync_count  : natural;
        variable vsync_count  : natural;
        variable fs_count     : natural;
        variable px_val       : natural;
        variable py_val       : natural;
    begin
        -- Release reset
        wait until rising_edge(pixel_clk);
        rst <= '0';
        -- After reset deasserts, DUT runs on next rising_edge.
        -- h_ctr=0, v_ctr=0 -> outputs for (0,0) computed.
        -- Need an extra wait to see DUT outputs (VHDL testbench timing).
        wait until rising_edge(pixel_clk);
        wait until rising_edge(pixel_clk);

        -----------------------------------------------------------------
        -- Test 1: Verify frame_start pulses at (0,0)
        -----------------------------------------------------------------
        report "Test 1: frame_start at (0,0)";
        -- The DUT should have pulsed frame_start when h_ctr=0, v_ctr=0.
        -- That was the previous clock. Check the registered output.
        check(frame_start = '1', "frame_start should pulse at (0,0)");

        -- Next cycle should have frame_start = 0
        wait until rising_edge(pixel_clk);
        check(frame_start = '0', "frame_start should be 0 after (0,0)");

        -----------------------------------------------------------------
        -- Test 2: Run one full frame, count active/hsync/vsync cycles
        -----------------------------------------------------------------
        report "Test 2: Full frame counting";
        -- Wait until the next frame_start to begin fresh counting.
        for cyc in 0 to FRAME_CLKS + 10 loop
            wait until rising_edge(pixel_clk);
            if frame_start = '1' then
                exit;
            end if;
            check(cyc < FRAME_CLKS + 10, "Timeout waiting for frame_start");
        end loop;

        -- Now count for exactly one frame (FRAME_CLKS cycles).
        -- The outputs are registered so we see the result of the
        -- previous clock's computation. Count starting now.
        active_count := 0;
        hsync_count  := 0;
        vsync_count  := 0;
        for cyc in 0 to FRAME_CLKS - 1 loop
            wait until rising_edge(pixel_clk);
            if active = '1' then
                active_count := active_count + 1;
            end if;
            if hsync = '1' then
                hsync_count := hsync_count + 1;
            end if;
            if vsync = '1' then
                vsync_count := vsync_count + 1;
            end if;
        end loop;

        -- active should be high for h_active * v_active = 8*4 = 32
        check(active_count = 32, "active count = 32, got " & integer'image(active_count));

        -- hsync should be high for h_sync_width * v_total = 2*7 = 14
        check(hsync_count = 14, "hsync count = 14, got " & integer'image(hsync_count));

        -- vsync should be high for v_sync_width * h_total = 1*14 = 14
        check(vsync_count = 14, "vsync count = 14, got " & integer'image(vsync_count));

        -----------------------------------------------------------------
        -- Test 3: Verify pixel_x/pixel_y during active region
        -----------------------------------------------------------------
        report "Test 3: pixel_x/pixel_y values";
        -- Wait for next frame_start
        for cyc in 0 to FRAME_CLKS + 10 loop
            wait until rising_edge(pixel_clk);
            if frame_start = '1' then
                exit;
            end if;
        end loop;

        -- At this point frame_start='1', meaning h_ctr=0, v_ctr=0 was
        -- just output. The registered outputs now show (0,0).
        -- Check active area pixel coordinates over one full frame.
        -- Outputs reflect the current h_ctr/v_ctr value that was
        -- computed at this rising_edge.
        for v in 0 to V_TOTAL - 1 loop
            for h in 0 to H_TOTAL - 1 loop
                -- On the first iteration (v=0,h=0), we already have
                -- the output for (0,0) registered from the clock edge
                -- where frame_start was detected.
                if v = 0 and h = 0 then
                    -- Already at this clock edge, check directly
                    null;
                else
                    wait until rising_edge(pixel_clk);
                end if;

                if h < 8 and v < 4 then
                    check(active = '1',
                          "active at h=" & integer'image(h) & " v=" & integer'image(v));
                    px_val := to_integer(unsigned(pixel_x));
                    py_val := to_integer(unsigned(pixel_y));
                    check(px_val = h,
                          "pixel_x=" & integer'image(px_val) & " expected " & integer'image(h));
                    check(py_val = v,
                          "pixel_y=" & integer'image(py_val) & " expected " & integer'image(v));
                else
                    check(active = '0',
                          "inactive at h=" & integer'image(h) & " v=" & integer'image(v));
                end if;
            end loop;
        end loop;

        -----------------------------------------------------------------
        -- Test 4: Second frame starts (frame_start pulses again)
        -----------------------------------------------------------------
        report "Test 4: Second frame_start";
        -- We should be right at the start of the next frame
        fs_count := 0;
        for cyc in 0 to 5 loop
            wait until rising_edge(pixel_clk);
            if frame_start = '1' then
                fs_count := fs_count + 1;
                exit;
            end if;
        end loop;
        check(fs_count = 1, "Second frame_start detected");

        -----------------------------------------------------------------
        report "=== ALL GFX_SCANOUT_TIMING TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
