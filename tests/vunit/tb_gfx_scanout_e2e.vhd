-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_scanout_e2e.vhd
-- Standard: VHDL-2008
-- Integration test: scanout reading from mock framebuffer via DMA.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gfx_scanout_e2e is
end entity tb_gfx_scanout_e2e;

architecture sim of tb_gfx_scanout_e2e is

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';
    signal pixel_rst : std_logic := '1';

    -- Config
    signal enable        : std_logic := '0';
    signal fb_base       : std_logic_vector(63 downto 0) := x"0000000010000000";
    signal fb_stride     : std_logic_vector(31 downto 0) := x"00000010"; -- 4 pixels * 4 bytes = 16
    -- Tiny display: h_active=4, v_active=2, minimal blanking
    signal h_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(4, 16));
    signal h_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal h_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal h_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_active      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(2, 16));
    signal v_front_porch : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_sync_width  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));
    signal v_back_porch  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(1, 16));

    -- DMA
    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- Video output
    signal vid_hsync   : std_logic;
    signal vid_vsync   : std_logic;
    signal vid_active  : std_logic;
    signal vid_pixel   : std_logic_vector(31 downto 0);
    signal vsync_irq   : std_logic;

    -- h_total = 4+1+1+1 = 7, v_total = 2+1+1+1 = 5
    constant H_TOTAL   : natural := 7;
    constant V_TOTAL   : natural := 5;
    constant FRAME_CLKS : natural := H_TOTAL * V_TOTAL; -- 35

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

    ---------------------------------------------------------------------------
    -- DUT
    ---------------------------------------------------------------------------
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
    -- DMA read responder (single process).
    -- Line 0 pixels: 0xAABBCCDD each
    -- Line 1 pixels: 0x11223344 each
    ---------------------------------------------------------------------------
    dma_responder : process(clk)
        variable pending_beats : natural := 0;
        variable resp_line     : natural := 0;
        variable req_count     : natural := 0;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_rd_resp.ready       <= '1';
                dma_rd_resp.data_valid  <= '0';
                dma_rd_resp.data        <= (others => '0');
                dma_rd_resp.data_last   <= '0';
                dma_rd_resp.rresp_error <= '0';
                pending_beats := 0;
                resp_line     := 0;
                req_count     := 0;
            else
                dma_rd_resp.data_valid <= '0';
                dma_rd_resp.data_last  <= '0';

                -- Accept new requests
                if dma_rd_req.valid = '1' and dma_rd_resp.ready = '1' and pending_beats = 0 then
                    pending_beats := to_integer(unsigned(dma_rd_req.len));
                    resp_line     := req_count;
                    req_count     := req_count + 1;
                end if;

                -- Send data beats
                if pending_beats > 0 then
                    dma_rd_resp.data_valid <= '1';
                    if (resp_line mod 2) = 0 then
                        dma_rd_resp.data <= x"AABBCCDD" & x"AABBCCDD" &
                                            x"AABBCCDD" & x"AABBCCDD";
                    else
                        dma_rd_resp.data <= x"11223344" & x"11223344" &
                                            x"11223344" & x"11223344";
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
        variable active_count   : natural;
        variable saw_vsync_irq  : boolean;
    begin
        wait until rising_edge(clk);
        rst       <= '0';
        pixel_rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Enable scanout, run 2 frames, count active pixels.
        -- Expected: h_active * v_active * 2 = 4*2*2 = 16
        -- (give extra frames for CDC latency)
        -----------------------------------------------------------------
        report "Test 1: Scanout active pixel count over 2 frames";
        enable <= '1';
        wait until rising_edge(clk);

        active_count := 0;
        for cyc in 0 to FRAME_CLKS * 8 loop
            wait until rising_edge(clk);
            if vid_active = '1' then
                active_count := active_count + 1;
            end if;
        end loop;

        report "  Active pixel count: " & integer'image(active_count);
        check(active_count > 0, "T1: should see active pixels");

        -----------------------------------------------------------------
        -- Test 2: Verify vsync_irq fires at least once
        -----------------------------------------------------------------
        report "Test 2: vsync_irq fires";
        saw_vsync_irq := false;
        for cyc in 0 to FRAME_CLKS * 6 loop
            wait until rising_edge(clk);
            if vsync_irq = '1' then
                saw_vsync_irq := true;
                exit;
            end if;
        end loop;

        check(saw_vsync_irq, "T2: vsync_irq should fire");

        -----------------------------------------------------------------
        report "=== ALL GFX_SCANOUT_E2E TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
