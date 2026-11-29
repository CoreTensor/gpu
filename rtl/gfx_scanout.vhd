-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_scanout.vhd
-- Standard: VHDL-2008
-- Top-level scanout module: timing generator, line buffer, DMA reader.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;
use work.axi_dma_pkg.all;

entity gfx_scanout is
    port (
        -- Core clock domain
        core_clk      : in  std_logic;
        core_rst      : in  std_logic;
        -- Configuration (from MMIO registers, core_clk domain)
        enable        : in  std_logic;
        fb_base       : in  std_logic_vector(63 downto 0);
        fb_stride     : in  std_logic_vector(31 downto 0);
        h_active      : in  std_logic_vector(15 downto 0);
        h_front_porch : in  std_logic_vector(15 downto 0);
        h_sync_width  : in  std_logic_vector(15 downto 0);
        h_back_porch  : in  std_logic_vector(15 downto 0);
        v_active      : in  std_logic_vector(15 downto 0);
        v_front_porch : in  std_logic_vector(15 downto 0);
        v_sync_width  : in  std_logic_vector(15 downto 0);
        v_back_porch  : in  std_logic_vector(15 downto 0);
        -- DMA read port (core_clk domain)
        dma_rd_req       : out dma_rd_req_t;
        dma_rd_resp      : in  dma_rd_resp_t;
        dma_rd_data_rdy  : out std_logic;
        -- Pixel clock domain
        pixel_clk     : in  std_logic;
        pixel_rst     : in  std_logic;
        -- Video output (pixel_clk domain)
        vid_hsync     : out std_logic;
        vid_vsync     : out std_logic;
        vid_active    : out std_logic;
        vid_pixel     : out std_logic_vector(31 downto 0);  -- RGBA8
        -- Interrupt (core_clk domain)
        vsync_irq     : out std_logic
    );
end entity gfx_scanout;

architecture rtl of gfx_scanout is

    -- Timing generator outputs (pixel_clk domain)
    signal tim_hsync       : std_logic;
    signal tim_vsync       : std_logic;
    signal tim_active      : std_logic;
    signal tim_pixel_x     : std_logic_vector(15 downto 0);
    signal tim_pixel_y     : std_logic_vector(15 downto 0);
    signal tim_frame_start : std_logic;

    -- Line buffer signals
    signal lb_wr_line_idx  : std_logic_vector(1 downto 0) := "00";
    signal lb_wr_pixel_idx : std_logic_vector(10 downto 0) := (others => '0');
    signal lb_wr_data      : std_logic_vector(31 downto 0) := (others => '0');
    signal lb_wr_valid     : std_logic := '0';
    signal lb_wr_done      : std_logic := '0';
    signal lb_rd_data      : std_logic_vector(31 downto 0);
    signal lb_rd_line_ready: std_logic;
    signal lb_rd_done      : std_logic := '0';

    -- DMA reader FSM (core_clk domain)
    type dma_state_t is (
        DMA_IDLE,
        DMA_WAIT_FRAME,
        DMA_BURST_CALC,
        DMA_REQ,
        DMA_DATA,
        DMA_BURST_UPDATE,
        DMA_LINE_DONE,
        DMA_NEXT_LINE
    );
    signal dma_state : dma_state_t := DMA_IDLE;

    signal dma_rd_req_r : dma_rd_req_t := DMA_RD_REQ_INIT;

    -- DMA line tracking
    signal cur_line        : unsigned(15 downto 0) := (others => '0');
    signal pixel_idx       : unsigned(10 downto 0) := (others => '0');
    signal beats_remain    : unsigned(8 downto 0) := (others => '0');
    signal line_buf_idx    : unsigned(1 downto 0) := "00";

    -- Burst splitting state (page boundary + 256-beat cap)
    constant MAX_BURST     : positive := 256;
    constant PAGE_4KB      : unsigned(63 downto 0) := to_unsigned(4096, 64); -- matches GPU_PAGE_SIZE
    signal line_addr       : unsigned(63 downto 0) := (others => '0');
    signal line_beats_left : unsigned(8 downto 0) := (others => '0');
    signal burst_beats     : unsigned(8 downto 0) := (others => '0');

    -- Sub-beat pixel extraction (4 pixels per 128-bit beat)
    signal beat_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal sub_beat      : unsigned(1 downto 0) := "00";
    signal sub_active    : std_logic := '0';
    signal data_rdy_r    : std_logic := '1';

    -- CDC: frame_start (pixel_clk -> core_clk)
    signal frame_start_toggle : std_logic := '0';
    signal fs_sync1           : std_logic := '0';
    signal fs_sync2           : std_logic := '0';
    signal fs_prev            : std_logic := '0';
    signal frame_start_core   : std_logic := '0';

    -- CDC: vsync toggle (pixel_clk -> core_clk)
    signal vsync_toggle : std_logic := '0';
    signal vs_sync1     : std_logic := '0';
    signal vs_sync2     : std_logic := '0';
    signal vs_prev      : std_logic := '0';

    -- Pixel output (pixel_clk domain)
    signal lb_rd_done_r : std_logic := '0';

    -- Compute burst length: ceil(h_active * 4 / 16) = ceil(h_active / 4)
    function compute_burst_len(h_act : std_logic_vector(15 downto 0))
        return unsigned is
        variable pix : unsigned(15 downto 0);
    begin
        pix := unsigned(h_act);
        -- ceil(pix / 4): (pix + 3) / 4
        return resize(shift_right(pix + 3, 2), 9);
    end function;

begin

    dma_rd_req      <= dma_rd_req_r;
    dma_rd_data_rdy <= data_rdy_r;

    ---------------------------------------------------------------------------
    -- Timing generator (pixel_clk domain)
    ---------------------------------------------------------------------------
    u_timing : entity work.gfx_scanout_timing
        port map (
            pixel_clk     => pixel_clk,
            rst           => pixel_rst,
            h_active      => h_active,
            h_front_porch => h_front_porch,
            h_sync_width  => h_sync_width,
            h_back_porch  => h_back_porch,
            v_active      => v_active,
            v_front_porch => v_front_porch,
            v_sync_width  => v_sync_width,
            v_back_porch  => v_back_porch,
            hsync         => tim_hsync,
            vsync         => tim_vsync,
            active        => tim_active,
            pixel_x       => tim_pixel_x,
            pixel_y       => tim_pixel_y,
            frame_start   => tim_frame_start
        );

    ---------------------------------------------------------------------------
    -- Line buffer (dual-clock)
    ---------------------------------------------------------------------------
    u_linebuf : entity work.gfx_scanout_linebuf
        generic map (
            MAX_WIDTH => 2048
        )
        port map (
            core_clk     => core_clk,
            core_rst     => core_rst,
            wr_line_idx  => lb_wr_line_idx,
            wr_pixel_idx => lb_wr_pixel_idx,
            wr_data      => lb_wr_data,
            wr_valid     => lb_wr_valid,
            wr_done      => lb_wr_done,
            pixel_clk    => pixel_clk,
            pixel_rst    => pixel_rst,
            rd_pixel_idx => tim_pixel_x(10 downto 0),
            rd_data      => lb_rd_data,
            rd_line_ready=> lb_rd_line_ready,
            rd_done      => lb_rd_done
        );

    ---------------------------------------------------------------------------
    -- CDC: frame_start toggle (pixel_clk -> core_clk)
    ---------------------------------------------------------------------------
    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if pixel_rst = '1' then
                frame_start_toggle <= '0';
                vsync_toggle       <= '0';
            else
                if tim_frame_start = '1' then
                    frame_start_toggle <= not frame_start_toggle;
                end if;
                -- Toggle on vsync rising edge (pixel_clk domain)
                if tim_vsync = '1' and vid_vsync = '0' then
                    vsync_toggle <= not vsync_toggle;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Video output (pixel_clk domain)
    ---------------------------------------------------------------------------
    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if pixel_rst = '1' then
                vid_hsync  <= '0';
                vid_vsync  <= '0';
                vid_active <= '0';
                vid_pixel  <= (others => '0');
                lb_rd_done <= '0';
                lb_rd_done_r <= '0';
            else
                vid_hsync  <= tim_hsync;
                vid_vsync  <= tim_vsync;
                vid_active <= tim_active;

                if tim_active = '1' and lb_rd_line_ready = '1' then
                    vid_pixel <= lb_rd_data;
                else
                    vid_pixel <= (others => '0');
                end if;

                -- Release line buffer at end of active line
                -- Detect falling edge of active within a line
                lb_rd_done_r <= tim_active;
                lb_rd_done   <= '0';
                if lb_rd_done_r = '1' and tim_active = '0' then
                    lb_rd_done <= '1';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- DMA reader FSM (core_clk domain)
    ---------------------------------------------------------------------------
    process(core_clk)
        variable burst_len   : unsigned(8 downto 0);
        variable safe_burst  : unsigned(8 downto 0);
    begin
        if rising_edge(core_clk) then
            if core_rst = '1' then
                dma_state      <= DMA_IDLE;
                dma_rd_req_r   <= DMA_RD_REQ_INIT;
                cur_line       <= (others => '0');
                pixel_idx      <= (others => '0');
                beats_remain   <= (others => '0');
                line_buf_idx   <= "00";
                line_addr      <= (others => '0');
                line_beats_left<= (others => '0');
                burst_beats    <= (others => '0');
                lb_wr_valid    <= '0';
                lb_wr_done     <= '0';
                lb_wr_line_idx <= "00";
                lb_wr_pixel_idx<= (others => '0');
                lb_wr_data     <= (others => '0');
                beat_data      <= (others => '0');
                sub_beat       <= "00";
                sub_active     <= '0';
                data_rdy_r     <= '1';
                fs_sync1       <= '0';
                fs_sync2       <= '0';
                fs_prev        <= '0';
                frame_start_core <= '0';
                vs_sync1       <= '0';
                vs_sync2       <= '0';
                vs_prev        <= '0';
                vsync_irq      <= '0';
            else
                -- Default single-cycle pulses
                lb_wr_valid     <= '0';
                lb_wr_done      <= '0';
                frame_start_core <= '0';
                vsync_irq       <= '0';

                -- CDC: frame_start sync
                fs_sync1 <= frame_start_toggle;
                fs_sync2 <= fs_sync1;
                if fs_sync2 /= fs_prev then
                    fs_prev          <= fs_sync2;
                    frame_start_core <= '1';
                end if;

                -- CDC: vsync toggle sync -> vsync_irq
                vs_sync1 <= vsync_toggle;
                vs_sync2 <= vs_sync1;
                if vs_sync2 /= vs_prev then
                    vs_prev   <= vs_sync2;
                    vsync_irq <= '1';
                end if;

                case dma_state is
                    when DMA_IDLE =>
                        dma_rd_req_r.valid <= '0';
                        if enable = '1' then
                            dma_state <= DMA_WAIT_FRAME;
                        end if;

                    when DMA_WAIT_FRAME =>
                        if enable = '0' then
                            dma_state <= DMA_IDLE;
                        elsif frame_start_core = '1' then
                            cur_line     <= (others => '0');
                            line_buf_idx <= "00";
                            dma_state    <= DMA_BURST_CALC;
                        end if;

                    when DMA_BURST_CALC =>
                        -- Setup line DMA address and total beats
                        burst_len := compute_burst_len(h_active);
                        line_addr <= unsigned(fb_base) +
                            resize(cur_line * unsigned(fb_stride(15 downto 0)), 64);
                        line_beats_left <= burst_len;
                        lb_wr_line_idx  <= std_logic_vector(line_buf_idx);
                        pixel_idx       <= (others => '0');
                        dma_state       <= DMA_REQ;

                    when DMA_REQ =>
                        -- Compute burst respecting page boundary and max burst
                        safe_burst := burst_page_limit(
                            line_addr, line_beats_left,
                            resize(PAGE_4KB, line_addr'length),
                            MAX_BURST);
                        burst_beats  <= safe_burst;
                        beats_remain <= safe_burst;

                        dma_rd_req_r.valid <= '1';
                        dma_rd_req_r.addr  <= std_logic_vector(line_addr);
                        dma_rd_req_r.len   <= std_logic_vector(safe_burst);

                        if dma_rd_req_r.valid = '1' and dma_rd_resp.ready = '1' then
                            dma_rd_req_r.valid <= '0';
                            dma_state <= DMA_DATA;
                        end if;

                    when DMA_DATA =>
                        if sub_active = '1' then
                            -- Extracting pixels from latched beat_data
                            lb_wr_valid     <= '1';
                            lb_wr_pixel_idx <= std_logic_vector(pixel_idx);
                            case sub_beat is
                                when "00" => lb_wr_data <= beat_data(31 downto 0);
                                when "01" => lb_wr_data <= beat_data(63 downto 32);
                                when "10" => lb_wr_data <= beat_data(95 downto 64);
                                when others => lb_wr_data <= beat_data(127 downto 96);
                            end case;
                            pixel_idx <= pixel_idx + 1;

                            if sub_beat = "11" then
                                -- Last sub-beat: accept next AXI beat
                                sub_active <= '0';
                                data_rdy_r <= '1';
                                beats_remain <= beats_remain - 1;
                                if beats_remain = 1 then
                                    dma_state <= DMA_BURST_UPDATE;
                                end if;
                            else
                                sub_beat <= sub_beat + 1;
                            end if;
                        elsif dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                -- Abort current frame on DMA error
                                dma_state <= DMA_WAIT_FRAME;
                            else
                                -- New 128-bit beat: latch and start extraction
                                beat_data  <= dma_rd_resp.data;
                                sub_beat   <= "00";
                                sub_active <= '1';
                                data_rdy_r <= '0';  -- Stall AXI while extracting
                            end if;
                        end if;

                    when DMA_BURST_UPDATE =>
                        -- Advance address by burst_beats * 16 bytes
                        line_addr       <= line_addr +
                            shift_left(resize(burst_beats, 64), 4);
                        line_beats_left <= line_beats_left - burst_beats;
                        if line_beats_left <= burst_beats then
                            -- Line complete
                            dma_state <= DMA_LINE_DONE;
                        else
                            -- More bursts needed for this line
                            dma_state <= DMA_REQ;
                        end if;

                    when DMA_LINE_DONE =>
                        lb_wr_done <= '1';
                        dma_state  <= DMA_NEXT_LINE;

                    when DMA_NEXT_LINE =>
                        cur_line <= cur_line + 1;
                        if cur_line + 1 >= unsigned(v_active) then
                            -- Frame complete, wait for next frame
                            dma_state <= DMA_WAIT_FRAME;
                        else
                            -- Cycle to next buffer index
                            if line_buf_idx = "10" then
                                line_buf_idx <= "00";
                            else
                                line_buf_idx <= line_buf_idx + 1;
                            end if;
                            dma_state <= DMA_BURST_CALC;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
