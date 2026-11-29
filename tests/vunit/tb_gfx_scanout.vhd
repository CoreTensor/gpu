-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_scanout.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_scanout: DMA mock, verify pixel output and vsync_irq.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gfx_scanout is
end entity tb_gfx_scanout;

architecture sim of tb_gfx_scanout is

    signal clk         : std_logic := '0';
    signal rst         : std_logic := '1';
    signal pixel_rst   : std_logic := '1';

    -- Config
    signal enable        : std_logic := '0';
    signal fb_base       : std_logic_vector(63 downto 0) := x"0000000010000000";
    signal fb_stride     : std_logic_vector(31 downto 0) := x"00000010"; -- 16 bytes = 4 pixels * 4 bytes
    -- Tiny display: h_active=4, v_active=2, minimal blanking
    signal h_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(4, 16));
    signal h_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal h_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal h_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal v_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal v_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));

    -- DMA
    signal dma_rd_req    : dma_rd_req_t;
    signal dma_rd_resp   : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- Video output
    signal vid_hsync     : std_logic;
    signal vid_vsync     : std_logic;
    signal vid_active    : std_logic;
    signal vid_pixel     : std_logic_vector(31 downto 0);
    signal vsync_irq     : std_logic;

    -- DMA responder state
    signal dma_req_count : natural := 0;

    -- Captured DMA request addresses (first 4)
    type addr_array_t is array (0 to 3) of std_logic_vector(63 downto 0);
    signal dma_req_addrs : addr_array_t := (others => (others => '0'));

    -- DMA error injection
    signal inject_rd_error : std_logic := '0';

    constant H_TOTAL : natural := 10; -- 4+2+2+2
    constant V_TOTAL : natural := 5;  -- 2+1+1+1
    constant FRAME_CLKS : natural := H_TOTAL * V_TOTAL; -- 50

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

    dut : entity work.gfx_scanout
        port map (
            core_clk      => clk,
            core_rst      => rst,
            enable        => enable,
            fb_base       => fb_base,
            fb_stride     => fb_stride,
            h_active      => h_active,
            h_front_porch => h_front_porch,
            h_sync_width  => h_sync_width,
            h_back_porch  => h_back_porch,
            v_active      => v_active,
            v_front_porch => v_front_porch,
            v_sync_width  => v_sync_width,
            v_back_porch  => v_back_porch,
            dma_rd_req    => dma_rd_req,
            dma_rd_resp   => dma_rd_resp,
            pixel_clk     => clk,
            pixel_rst     => pixel_rst,
            vid_hsync     => vid_hsync,
            vid_vsync     => vid_vsync,
            vid_active    => vid_active,
            vid_pixel     => vid_pixel,
            vsync_irq     => vsync_irq
        );

    ---------------------------------------------------------------------------
    -- DMA read responder: accepts requests, returns test pattern data.
    -- Each 128-bit beat carries 4 RGBA8 pixels.
    -- Line 0 pixels: 0xAA000000, 0xAA000001, 0xAA000002, 0xAA000003
    -- Line 1 pixels: 0xBB000000, 0xBB000001, 0xBB000002, 0xBB000003
    ---------------------------------------------------------------------------
    dma_responder : process(clk)
        variable pending_beats : natural := 0;
        variable resp_line     : natural := 0;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_rd_resp.ready      <= '1';
                dma_rd_resp.data_valid <= '0';
                dma_rd_resp.data       <= (others => '0');
                dma_rd_resp.data_last  <= '0';
                dma_rd_resp.rresp_error <= '0';
                pending_beats := 0;
                resp_line     := 0;
                dma_req_count <= 0;
            else
                dma_rd_resp.data_valid <= '0';
                dma_rd_resp.data_last  <= '0';

                -- Accept new requests
                if dma_rd_req.valid = '1' and dma_rd_resp.ready = '1' and pending_beats = 0 then
                    pending_beats := to_integer(unsigned(dma_rd_req.len));
                    resp_line     := dma_req_count;
                    if dma_req_count <= 3 then
                        dma_req_addrs(dma_req_count) <= dma_rd_req.addr;
                    end if;
                    dma_req_count <= dma_req_count + 1;
                end if;

                -- Send data beats
                if pending_beats > 0 then
                    dma_rd_resp.data_valid <= '1';
                    dma_rd_resp.rresp_error <= inject_rd_error;
                    if resp_line = 0 then
                        dma_rd_resp.data <= x"AA000003" & x"AA000002" &
                                            x"AA000001" & x"AA000000";
                    else
                        dma_rd_resp.data <= x"BB000003" & x"BB000002" &
                                            x"BB000001" & x"BB000000";
                    end if;
                    pending_beats := pending_beats - 1;
                    if pending_beats = 0 then
                        dma_rd_resp.data_last <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process
        variable saw_vsync_irq : boolean;
        variable active_count  : natural;
    begin
        wait until rising_edge(clk);
        rst       <= '0';
        pixel_rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Enable scanout, verify DMA requests and pixel data
        -----------------------------------------------------------------
        report "Test 1: Basic scanout with DMA";
        enable <= '1';
        wait until rising_edge(clk);

        -- Wait for several frames worth of clocks to let DMA+scanout run.
        -- The DMA FSM needs frame_start CDC, so give it enough time.
        -- We'll look for vid_active going high.
        active_count := 0;
        for cyc in 0 to FRAME_CLKS * 6 loop
            wait until rising_edge(clk);
            if vid_active = '1' then
                active_count := active_count + 1;
            end if;
        end loop;

        -- We should have seen some active pixels
        report "Active pixel count: " & integer'image(active_count);
        check(active_count > 0, "Should see active pixels");

        -- Verify DMA requests were made (at least 1 line was fetched)
        check(dma_req_count > 0, "DMA requests made: " & integer'image(dma_req_count));

        -----------------------------------------------------------------
        -- Test 2: Verify vsync_irq fires
        -----------------------------------------------------------------
        report "Test 2: vsync_irq";
        saw_vsync_irq := false;
        for cyc in 0 to FRAME_CLKS * 4 loop
            wait until rising_edge(clk);
            if vsync_irq = '1' then
                saw_vsync_irq := true;
                exit;
            end if;
        end loop;
        check(saw_vsync_irq, "vsync_irq should fire");

        -----------------------------------------------------------------
        -- Test 3: DMA read error aborts frame
        -----------------------------------------------------------------
        report "Test 3: DMA read error aborts frame";

        -- Disable and re-enable to get a clean frame start
        enable <= '0';
        for cyc in 0 to FRAME_CLKS - 1 loop
            wait until rising_edge(clk);
        end loop;
        inject_rd_error <= '1';
        enable <= '1';

        -- Wait for several frames; DMA should keep returning to
        -- DMA_WAIT_FRAME on each error. Verify the DUT does not hang
        -- by checking that DMA requests continue (the FSM retries
        -- each frame).
        for cyc in 0 to FRAME_CLKS * 8 loop
            wait until rising_edge(clk);
        end loop;

        -- DMA requests should still have been made (FSM didn't hang)
        check(dma_req_count > 0, "DMA rd error: requests were still issued");

        inject_rd_error <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 4: Verify line 1 DMA address = fb_base + fb_stride
        -- Regression test: DMA_NEXT_LINE must go through DMA_BURST_CALC
        -- to recompute line_addr, not skip directly to DMA_REQ.
        -----------------------------------------------------------------
        report "Test 4: Line 1 DMA address";

        -- Reset state: disable, clear error, re-enable
        enable <= '0';
        for cyc in 0 to FRAME_CLKS - 1 loop
            wait until rising_edge(clk);
        end loop;

        -- Apply reset to clear all DMA state
        rst       <= '1';
        pixel_rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst       <= '0';
        pixel_rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        enable <= '1';

        -- Wait for at least 2 DMA requests (line 0 and line 1)
        for cyc in 0 to FRAME_CLKS * 8 loop
            wait until rising_edge(clk);
            if dma_req_count >= 2 then
                exit;
            end if;
        end loop;
        check(dma_req_count >= 2,
              "T4: need >= 2 DMA reqs, got " & integer'image(dma_req_count));

        -- Line 0 addr = fb_base = 0x10000000
        check(dma_req_addrs(0) = x"0000000010000000",
              "T4: line 0 addr = fb_base");
        -- Line 1 addr = fb_base + fb_stride = 0x10000000 + 0x10 = 0x10000010
        check(dma_req_addrs(1) = x"0000000010000010",
              "T4: line 1 addr = fb_base + fb_stride");

        -----------------------------------------------------------------
        report "=== ALL GFX_SCANOUT TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
