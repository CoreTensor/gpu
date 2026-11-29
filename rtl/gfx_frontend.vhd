-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_frontend.vhd
-- Standard: VHDL-2008
-- Graphics frontend orchestrator: accepts BEGIN_RENDERPASS / DRAW /
-- END_RENDERPASS commands from cmd_streamer and coordinates vertex
-- dispatch, flush, and completion.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.gpu_gfx_pkg.all;
use work.axi_dma_pkg.all;

entity gfx_frontend is
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;
        -- Command input (from cmd_streamer)
        cmd_valid      : in  std_logic;
        cmd_header     : in  cmd_header_t;
        cmd_data       : in  std_logic_vector(255 downto 0);
        cmd_ready      : out std_logic;
        -- DMA read (for vertex data / bin list reads)
        dma_rd_req     : out dma_rd_req_t;
        dma_rd_resp    : in  dma_rd_resp_t;
        -- DMA write (for tile flush to framebuffer)
        dma_wr_req     : out dma_wr_req_t;
        dma_wr_data    : out dma_wr_data_t;
        dma_wr_resp    : in  dma_wr_resp_t;
        -- Workgroup output (to SM for VS/FS waves)
        wg_valid       : out std_logic;
        wg_desc        : out workgroup_desc_t;
        wg_ready       : in  std_logic;
        -- Fault output
        fault_valid    : out std_logic;
        fault_reason   : out std_logic_vector(31 downto 0);
        -- Status
        busy           : out std_logic;
        -- Renderpass done interrupt
        rp_done_pulse  : out std_logic
    );
end entity gfx_frontend;

architecture rtl of gfx_frontend is

    type gf_state_t is (
        GF_IDLE,
        GF_RENDERPASS,
        GF_DRAW_VS,
        GF_DRAW_DONE,
        GF_FLUSH,
        GF_RP_DONE
    );

    signal state : gf_state_t := GF_IDLE;

    -- Renderpass descriptor (latched)
    signal rp_desc     : renderpass_desc_t := RENDERPASS_DESC_INIT;

    -- Draw descriptor (latched)
    signal dd          : draw_desc_t := DRAW_DESC_INIT;

    -- Output registers
    signal cmd_ready_r : std_logic := '0';

    -- Vertex dispatch internal signals
    signal vd_draw_valid : std_logic := '0';
    signal vd_draw_desc  : draw_desc_t := DRAW_DESC_INIT;
    signal vd_draw_ready : std_logic;
    signal vd_wg_valid   : std_logic;
    signal vd_wg_desc    : workgroup_desc_t;
    signal vd_done       : std_logic;
    signal vd_busy       : std_logic;

begin

    cmd_ready   <= cmd_ready_r;
    wg_valid    <= vd_wg_valid;
    wg_desc     <= vd_wg_desc;

    -- DMA ports unused for now (placeholder for tile flush)
    dma_rd_req  <= DMA_RD_REQ_INIT;
    dma_wr_req  <= DMA_WR_REQ_INIT;
    dma_wr_data <= DMA_WR_DATA_INIT;

    ---------------------------------------------------------------------------
    -- Vertex dispatch sub-unit
    ---------------------------------------------------------------------------
    u_vertex_dispatch : entity work.gfx_vertex_dispatch
        port map (
            clk        => clk,
            rst        => rst,
            draw_valid => vd_draw_valid,
            draw_desc  => vd_draw_desc,
            draw_ready => vd_draw_ready,
            wg_valid   => vd_wg_valid,
            wg_desc    => vd_wg_desc,
            wg_ready   => wg_ready,
            done       => vd_done,
            busy       => vd_busy
        );

    ---------------------------------------------------------------------------
    -- Main FSM
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state         <= GF_IDLE;
                cmd_ready_r   <= '0';
                fault_valid   <= '0';
                fault_reason  <= (others => '0');
                busy          <= '0';
                rp_done_pulse <= '0';
                rp_desc       <= RENDERPASS_DESC_INIT;
                dd            <= DRAW_DESC_INIT;
                vd_draw_valid <= '0';
                vd_draw_desc  <= DRAW_DESC_INIT;
            else
                -- Default: clear pulses
                cmd_ready_r   <= '0';
                fault_valid   <= '0';
                rp_done_pulse <= '0';
                vd_draw_valid <= '0';

                case state is
                    -----------------------------------------------------------
                    -- IDLE: accept first command
                    -----------------------------------------------------------
                    when GF_IDLE =>
                        busy <= '0';

                        if cmd_valid = '1' and cmd_ready_r = '0' then
                            if cmd_header.opcode = OPC_BEGIN_RENDERPASS then
                                -- Latch renderpass descriptor from payload
                                rp_desc.fb_base    <= cmd_data(63 downto 0);
                                rp_desc.fb_stride  <= cmd_data(95 downto 64);
                                rp_desc.zb_base    <= cmd_data(159 downto 96);
                                rp_desc.zb_stride  <= cmd_data(191 downto 160);
                                rp_desc.width      <= cmd_data(207 downto 192);
                                rp_desc.height     <= cmd_data(223 downto 208);
                                rp_desc.color_fmt  <= cmd_data(225 downto 224);
                                rp_desc.depth_fmt  <= cmd_data(227 downto 226);
                                rp_desc.depth_func <= cmd_data(230 downto 228);
                                rp_desc.blend_mode    <= cmd_data(232 downto 231);
                                rp_desc.depth_write   <= cmd_data(233);
                                rp_desc.color_load_op <= cmd_data(235 downto 234);
                                rp_desc.depth_load_op <= cmd_data(237 downto 236);
                                rp_desc.color_store_op<= cmd_data(238);
                                rp_desc.depth_store_op<= cmd_data(239);
                                rp_desc.clear_color   <= cmd_data(255 downto 240) &
                                                         x"0000"; -- upper 16 bits in packed encoding
                                rp_desc.clear_depth   <= (others => '0'); -- default, extended in future
                                busy        <= '1';
                                cmd_ready_r <= '1';
                                state       <= GF_RENDERPASS;

                            elsif cmd_header.opcode = OPC_DRAW then
                                -- DRAW without active renderpass -> fault
                                fault_valid  <= '1';
                                fault_reason <= FAULT_ILLEGAL_PACKET;
                                cmd_ready_r  <= '1';

                            elsif cmd_header.opcode = OPC_END_RENDERPASS then
                                -- END_RENDERPASS without active renderpass -> fault
                                fault_valid  <= '1';
                                fault_reason <= FAULT_ILLEGAL_PACKET;
                                cmd_ready_r  <= '1';

                            else
                                -- Other opcodes: pass through
                                cmd_ready_r <= '1';
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- RENDERPASS: active renderpass, accept DRAW / END
                    -----------------------------------------------------------
                    when GF_RENDERPASS =>
                        if cmd_valid = '1' and cmd_ready_r = '0' then
                            if cmd_header.opcode = OPC_DRAW then
                                -- Latch draw descriptor from payload
                                dd.vertex_count <= cmd_data(31 downto 0);
                                dd.first_vertex <= cmd_data(63 downto 32);
                                dd.vs_addr      <= cmd_data(127 downto 64);
                                dd.fs_addr      <= cmd_data(191 downto 128);
                                dd.num_varyings <= cmd_data(197 downto 192);
                                dd.desc_root    <= cmd_data(255 downto 224);
                                state           <= GF_DRAW_VS;

                            elsif cmd_header.opcode = OPC_END_RENDERPASS then
                                state <= GF_FLUSH;

                            else
                                -- Other opcodes during renderpass: pass through
                                cmd_ready_r <= '1';
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- DRAW_VS: dispatch vertex shader waves
                    -----------------------------------------------------------
                    when GF_DRAW_VS =>
                        -- Drive vertex dispatch input for one cycle
                        if vd_busy = '0' and vd_draw_valid = '0' then
                            vd_draw_valid <= '1';
                            vd_draw_desc  <= dd;
                        end if;

                        -- Wait for vertex dispatch completion
                        if vd_done = '1' then
                            state <= GF_DRAW_DONE;
                        end if;

                    -----------------------------------------------------------
                    -- DRAW_DONE: signal cmd_ready, return to renderpass
                    -----------------------------------------------------------
                    when GF_DRAW_DONE =>
                        cmd_ready_r <= '1';
                        state       <= GF_RENDERPASS;

                    -----------------------------------------------------------
                    -- FLUSH: DMA-write tiles to framebuffer (stub)
                    -----------------------------------------------------------
                    when GF_FLUSH =>
                        -- Simplified: complete immediately
                        state <= GF_RP_DONE;

                    -----------------------------------------------------------
                    -- RP_DONE: pulse done, cmd_ready, go idle
                    -----------------------------------------------------------
                    when GF_RP_DONE =>
                        rp_done_pulse <= '1';
                        cmd_ready_r   <= '1';
                        busy          <= '0';
                        state         <= GF_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
