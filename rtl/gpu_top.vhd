-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_top.vhd
-- Standard: VHDL-2008
-- GPU top-level: fully integrated — PCI cfg, BAR0 MMIO, MSI-X, doorbells,
-- queue manager, 3x cmd_streamer, fence_unit, copy_engine, compute_frontend,
-- 2x sm_cluster, vm_walker, vm_tlb, fault_ring_writer, debug_trace,
-- gpu_dma_arbiter (11 read, 7 write channels).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.gpu_gfx_pkg.all;
use work.axi4lite_pkg.all;
use work.axi4_pkg.all;
use work.axi_dma_pkg.all;

entity gpu_top is
    generic (
        -- SM cluster configuration (defaults match gpu_hw_pkg constants)
        G_NUM_SM      : positive := 2;
        G_LANES       : positive := GPU_LANES;
        G_WAVES       : positive := GPU_WAVE_SLOTS;
        G_REGS        : positive := GPU_MAX_REGS;
        G_SHARED_MEM  : positive := GPU_SHARED_MEM_SIZE;
        G_ENABLE_GFX  : boolean  := true
    );
    port (
        clk             : in  std_logic;
        rst             : in  std_logic;

        -- AXI4-Lite slave (BAR0 MMIO)
        s_axi_in        : in  axi4lite_slave_in_t;
        s_axi_out       : out axi4lite_slave_out_t;

        -- AXI4 128-bit master (DMA to system memory)
        m_axi_out       : out axi4_m2s_t;
        m_axi_in        : in  axi4_s2m_t;

        -- AXI4-Lite master (MSI-X interrupt writes)
        msi_axi_out     : out axi4lite_master_out_t;
        msi_axi_in      : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

        -- PCIe configuration interface
        cfg_addr        : in  std_logic_vector(7 downto 0)  := (others => '0');
        cfg_wdata       : in  std_logic_vector(31 downto 0) := (others => '0');
        cfg_wen         : in  std_logic := '0';
        cfg_be          : in  std_logic_vector(3 downto 0)  := (others => '0');
        cfg_rdata       : out std_logic_vector(31 downto 0);
        cfg_ren         : in  std_logic := '0';

        -- BAR0 decode (for root complex address routing)
        bar0_base       : out std_logic_vector(63 downto 0);
        bar0_enabled    : out std_logic;
        bus_master_en   : out std_logic;

        -- Pixel clock domain (for scanout)
        pixel_clk       : in  std_logic := '0';
        pixel_rst       : in  std_logic := '0';

        -- Video output (pixel_clk domain)
        vid_hsync       : out std_logic;
        vid_vsync       : out std_logic;
        vid_active      : out std_logic;
        vid_pixel       : out std_logic_vector(31 downto 0);

        -- Direct interrupt (non-MSI fallback)
        irq             : out std_logic;

        -- Test harness sideband (all defaulted, existing users unaffected)
        qm_load_qid    : in  std_logic_vector(4 downto 0)  := (others => '0');
        qm_load_desc   : in  queue_desc_t                   := QUEUE_DESC_INIT;
        qm_load_valid  : in  std_logic                      := '0';
        db_ext_addr    : in  std_logic_vector(4 downto 0)   := (others => '0');
        db_ext_wdata   : in  std_logic_vector(31 downto 0)  := (others => '0');
        db_ext_wen     : in  std_logic                      := '0';
        sm0_done_out   : out std_logic;
        copy_done_out  : out std_logic;
        fault_out      : out std_logic;
        -- Debug: pipeline progress (sticky high-water mark)
        dbg_progress   : out std_logic_vector(3 downto 0) := "0000";
        -- Debug: SM0 pipeline state
        sm0_dbg_state  : out std_logic_vector(4 downto 0)
    );
end entity gpu_top;

architecture rtl of gpu_top is

    ---------------------------------------------------------------------------
    -- DMA arbiter channel counts
    ---------------------------------------------------------------------------
    constant NUM_RD_CH : positive := 11;
    constant NUM_WR_CH : positive := 7;

    ---------------------------------------------------------------------------
    -- DMA read channel indices
    ---------------------------------------------------------------------------
    constant RD_CH_CS_GFXC  : natural := 0;
    constant RD_CH_CS_ASYNC : natural := 1;
    constant RD_CH_CS_COPY  : natural := 2;
    constant RD_CH_COPY_ENG : natural := 3;
    constant RD_CH_VM_WALK  : natural := 4;
    constant RD_CH_SM0      : natural := 5;
    constant RD_CH_SM1      : natural := 6;
    constant RD_CH_COMP_FE  : natural := 7;
    constant RD_CH_FENCE    : natural := 8;
    constant RD_CH_GFX_FE   : natural := 9;
    constant RD_CH_SCANOUT  : natural := 10;

    ---------------------------------------------------------------------------
    -- DMA write channel indices
    ---------------------------------------------------------------------------
    constant WR_CH_FENCE     : natural := 0;
    constant WR_CH_COPY_ENG  : natural := 1;
    constant WR_CH_FAULT_WR  : natural := 2;
    constant WR_CH_SM0       : natural := 3;
    constant WR_CH_SM1       : natural := 4;
    constant WR_CH_DEBUG     : natural := 5;
    constant WR_CH_GFX_FE    : natural := 6;

    ---------------------------------------------------------------------------
    -- PCI config outputs
    ---------------------------------------------------------------------------
    signal msix_enable    : std_logic;
    signal msix_func_mask : std_logic;

    ---------------------------------------------------------------------------
    -- BAR0 MMIO outputs
    ---------------------------------------------------------------------------
    signal ctx_table_base : std_logic_vector(63 downto 0);
    signal ctx_table_size : std_logic_vector(31 downto 0);
    signal intr_enable    : std_logic_vector(31 downto 0);
    signal tlb_inv_pulse  : std_logic;

    ---------------------------------------------------------------------------
    -- Interrupt status (from engines)
    ---------------------------------------------------------------------------
    signal intr_status    : std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- MSI-X table access (stub - not wired to BAR0 decode yet)
    ---------------------------------------------------------------------------
    signal msi_tbl_addr   : std_logic_vector(7 downto 0)  := (others => '0');
    signal msi_tbl_wr_en  : std_logic := '0';
    signal msi_tbl_wr_data: std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- MSI-X IRQ interface
    ---------------------------------------------------------------------------
    signal msi_irq_req    : std_logic_vector(GPU_MSIX_NUM_VECTORS - 1 downto 0)
                            := (others => '0');

    -- IRQ pending for PCI config
    signal irq_pending    : std_logic;

    ---------------------------------------------------------------------------
    -- DMA arbiter bus signals
    ---------------------------------------------------------------------------
    signal arb_rd_req     : dma_rd_req_array_t(0 to NUM_RD_CH - 1)
                            := (others => DMA_RD_REQ_INIT);
    signal arb_rd_resp    : dma_rd_resp_array_t(0 to NUM_RD_CH - 1);
    signal arb_rd_data_rdy: std_logic_vector(0 to NUM_RD_CH - 1)
                            := (others => '1');
    signal copy_rd_data_rdy : std_logic;
    signal arb_wr_req     : dma_wr_req_array_t(0 to NUM_WR_CH - 1)
                            := (others => DMA_WR_REQ_INIT);
    signal arb_wr_data    : dma_wr_data_array_t(0 to NUM_WR_CH - 1)
                            := (others => DMA_WR_DATA_INIT);
    signal arb_wr_resp    : dma_wr_resp_array_t(0 to NUM_WR_CH - 1);
    signal arb_wr_bresp_rdy : std_logic_vector(0 to NUM_WR_CH - 1)
                              := (others => '1');

    ---------------------------------------------------------------------------
    -- Doorbell signals
    ---------------------------------------------------------------------------
    signal db_seq         : slv32_array_t(0 to GPU_TOTAL_QUEUES - 1);
    signal db_update      : std_logic_vector(GPU_TOTAL_QUEUES - 1 downto 0);

    -- Doorbell write decode (from BAR0 AXI writes to 0x1000..0x107C range)
    -- For Phase 8, decode doorbell writes from the BAR0 AXI write address.
    signal db_addr        : std_logic_vector(4 downto 0)  := (others => '0');
    signal db_wdata       : std_logic_vector(31 downto 0) := (others => '0');
    signal db_wen         : std_logic := '0';
    signal db_snoop_done  : std_logic := '0';  -- prevent multi-fire on AXI snoop

    ---------------------------------------------------------------------------
    -- Queue manager → cmd_streamer grant interfaces
    ---------------------------------------------------------------------------
    -- GFXC grant
    signal gfxc_grant_valid : std_logic;
    signal gfxc_grant_qid   : std_logic_vector(4 downto 0);
    signal gfxc_grant_base  : std_logic_vector(63 downto 0);
    signal gfxc_grant_size  : std_logic_vector(31 downto 0);
    signal gfxc_grant_rptr  : std_logic_vector(31 downto 0);
    signal gfxc_grant_wptr  : std_logic_vector(31 downto 0);
    signal gfxc_accept      : std_logic;
    signal gfxc_release     : std_logic;
    signal gfxc_new_rptr    : std_logic_vector(31 downto 0);

    -- ASYNC_C grant
    signal async_grant_valid : std_logic;
    signal async_grant_qid   : std_logic_vector(4 downto 0);
    signal async_grant_base  : std_logic_vector(63 downto 0);
    signal async_grant_size  : std_logic_vector(31 downto 0);
    signal async_grant_rptr  : std_logic_vector(31 downto 0);
    signal async_grant_wptr  : std_logic_vector(31 downto 0);
    signal async_accept      : std_logic;
    signal async_release     : std_logic;
    signal async_new_rptr    : std_logic_vector(31 downto 0);

    -- COPY grant
    signal copy_grant_valid : std_logic;
    signal copy_grant_qid   : std_logic_vector(4 downto 0);
    signal copy_grant_base  : std_logic_vector(63 downto 0);
    signal copy_grant_size  : std_logic_vector(31 downto 0);
    signal copy_grant_rptr  : std_logic_vector(31 downto 0);
    signal copy_grant_wptr  : std_logic_vector(31 downto 0);
    signal copy_accept      : std_logic;
    signal copy_release     : std_logic;
    signal copy_new_rptr    : std_logic_vector(31 downto 0);

    ---------------------------------------------------------------------------
    -- Cmd_streamer outputs (decoded commands)
    ---------------------------------------------------------------------------
    -- GFXC
    signal cs_gfxc_cmd_valid  : std_logic;
    signal cs_gfxc_cmd_header : cmd_header_t;
    signal cs_gfxc_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_gfxc_cmd_ready  : std_logic;

    -- ASYNC_C
    signal cs_async_cmd_valid  : std_logic;
    signal cs_async_cmd_header : cmd_header_t;
    signal cs_async_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_async_cmd_ready  : std_logic;

    -- COPY
    signal cs_copy_cmd_valid  : std_logic;
    signal cs_copy_cmd_header : cmd_header_t;
    signal cs_copy_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_copy_cmd_ready  : std_logic;

    ---------------------------------------------------------------------------
    -- Engine command inputs (after routing muxes)
    -- GHDL synthesis workaround: record fields decomposed, aggregated
    -- via concurrent assignments outside the routing process.
    ---------------------------------------------------------------------------
    -- Fence unit
    signal fence_cmd_valid  : std_logic;
    signal fence_cmd_header : cmd_header_t;
    signal fence_cmd_data   : std_logic_vector(255 downto 0);
    signal fence_cmd_ready  : std_logic;
    signal fence_ch_opcode  : std_logic_vector(7 downto 0);
    signal fence_ch_engine  : std_logic_vector(7 downto 0);
    signal fence_ch_len_dw  : std_logic_vector(7 downto 0);
    signal fence_ch_flags   : std_logic_vector(7 downto 0);

    -- Copy engine
    signal copy_cmd_valid   : std_logic;
    signal copy_cmd_header  : cmd_header_t;
    signal copy_cmd_data    : std_logic_vector(255 downto 0);
    signal copy_cmd_ready   : std_logic;
    signal copy_fault_valid : std_logic;
    signal copy_fault_entry : fault_entry_t;
    signal copy_ch_opcode   : std_logic_vector(7 downto 0);
    signal copy_ch_engine   : std_logic_vector(7 downto 0);
    signal copy_ch_len_dw   : std_logic_vector(7 downto 0);
    signal copy_ch_flags    : std_logic_vector(7 downto 0);

    -- Compute frontend
    signal comp_cmd_valid   : std_logic;
    signal comp_cmd_header  : cmd_header_t;
    signal comp_cmd_data    : std_logic_vector(255 downto 0);
    signal comp_cmd_ready   : std_logic;
    signal comp_ch_opcode   : std_logic_vector(7 downto 0);
    signal comp_ch_engine   : std_logic_vector(7 downto 0);
    signal comp_ch_len_dw   : std_logic_vector(7 downto 0);
    signal comp_ch_flags    : std_logic_vector(7 downto 0);

    ---------------------------------------------------------------------------
    -- Fence unit outputs
    ---------------------------------------------------------------------------
    signal fence_irq        : std_logic;
    signal fence_fault_valid: std_logic;
    signal fence_fault_va   : std_logic_vector(63 downto 0);
    signal fence_fault_reason : std_logic_vector(31 downto 0);

    ---------------------------------------------------------------------------
    -- Compute frontend → SM workgroup interface
    ---------------------------------------------------------------------------
    signal wg_valid         : std_logic;
    signal wg_desc          : workgroup_desc_t;
    signal wg_ready         : std_logic;
    signal comp_fe_fault_valid  : std_logic;
    signal comp_fe_fault_reason : std_logic_vector(31 downto 0);

    ---------------------------------------------------------------------------
    -- Graphics frontend → SM workgroup interface
    ---------------------------------------------------------------------------
    signal gfx_cmd_valid    : std_logic;
    signal gfx_cmd_header   : cmd_header_t;
    signal gfx_cmd_data     : std_logic_vector(255 downto 0);
    signal gfx_cmd_ready    : std_logic;
    signal gfx_ch_opcode    : std_logic_vector(7 downto 0);
    signal gfx_ch_engine    : std_logic_vector(7 downto 0);
    signal gfx_ch_len_dw    : std_logic_vector(7 downto 0);
    signal gfx_ch_flags     : std_logic_vector(7 downto 0);
    signal gfx_wg_valid     : std_logic;
    signal gfx_wg_desc      : workgroup_desc_t;
    signal gfx_wg_ready     : std_logic;
    signal gfx_fe_fault_valid  : std_logic;
    signal gfx_fe_fault_reason : std_logic_vector(31 downto 0);
    signal gfx_rp_done_pulse   : std_logic;

    -- Merged workgroup valid/desc (compute + gfx → round-robin)
    signal merged_wg_valid  : std_logic;
    signal merged_wg_desc   : workgroup_desc_t;
    signal merged_wg_ready  : std_logic;

    ---------------------------------------------------------------------------
    -- Scanout configuration (from BAR0 MMIO)
    ---------------------------------------------------------------------------
    signal scanout_enable     : std_logic;
    signal scanout_fb_base    : std_logic_vector(63 downto 0);
    signal scanout_fb_stride  : std_logic_vector(31 downto 0);
    signal scanout_h_active   : std_logic_vector(15 downto 0);
    signal scanout_h_fp       : std_logic_vector(15 downto 0);
    signal scanout_h_sync     : std_logic_vector(15 downto 0);
    signal scanout_h_bp       : std_logic_vector(15 downto 0);
    signal scanout_v_active   : std_logic_vector(15 downto 0);
    signal scanout_v_fp       : std_logic_vector(15 downto 0);
    signal scanout_v_sync     : std_logic_vector(15 downto 0);
    signal scanout_v_bp       : std_logic_vector(15 downto 0);
    signal vsync_irq          : std_logic;

    -- SM0/SM1 workgroup inputs (round-robin dispatch)
    signal sm0_wg_valid     : std_logic;
    signal sm0_wg_desc      : workgroup_desc_t;
    signal sm0_wg_ready     : std_logic;
    signal sm1_wg_valid     : std_logic;
    signal sm1_wg_desc      : workgroup_desc_t;
    signal sm1_wg_ready     : std_logic;

    -- SM completions
    signal sm0_done_valid   : std_logic;
    signal sm0_fault_valid  : std_logic;
    signal sm0_fault_reason : std_logic_vector(31 downto 0);

    signal sm1_done_valid   : std_logic;
    signal sm1_fault_valid  : std_logic;
    signal sm1_fault_reason : std_logic_vector(31 downto 0);

    -- SM round-robin selector (toggles per workgroup dispatch)
    signal sm_rr            : std_logic := '0';

    ---------------------------------------------------------------------------
    -- VM subsystem
    ---------------------------------------------------------------------------
    signal walker_req       : walker_req_t := WALKER_REQ_INIT;
    signal walker_resp      : walker_resp_t;

    ---------------------------------------------------------------------------
    -- Fault aggregation → fault_ring_writer
    -- GHDL synthesis workaround: record fields decomposed
    ---------------------------------------------------------------------------
    signal fault_agg_valid  : std_logic;
    signal fault_agg_entry  : fault_entry_t;
    signal fault_wr_irq     : std_logic;
    signal fa_reason        : std_logic_vector(31 downto 0);
    signal fa_engine        : std_logic_vector(15 downto 0);
    signal fa_vmid          : std_logic_vector(15 downto 0);
    signal fa_va            : std_logic_vector(63 downto 0);
    signal fa_info          : std_logic_vector(63 downto 0);

    ---------------------------------------------------------------------------
    -- Command-driven TLB invalidation (from OPC_TLB_INV)
    ---------------------------------------------------------------------------
    signal tlbinv_cmd_valid  : std_logic;
    signal tlbinv_cmd_data   : std_logic_vector(255 downto 0);
    signal tlbinv_cmd_ready  : std_logic;

    -- Combined TLB invalidation (MMIO or command-driven)
    signal tlb_inv_combined  : std_logic;
    signal tlb_inv_mode_comb : std_logic_vector(1 downto 0);
    signal tlb_inv_vmid_comb : std_logic_vector(3 downto 0);
    signal tlb_inv_va_comb   : std_logic_vector(63 downto 0);

    ---------------------------------------------------------------------------
    -- Command-driven WRITE_MMIO (from OPC_WRITE_MMIO)
    ---------------------------------------------------------------------------
    signal mmiowr_cmd_valid  : std_logic;
    signal mmiowr_cmd_data   : std_logic_vector(255 downto 0);
    signal mmiowr_cmd_ready  : std_logic;

    ---------------------------------------------------------------------------
    -- Perf counter pulse signals
    ---------------------------------------------------------------------------
    signal cnt_dispatch     : std_logic;
    signal cnt_wave_done    : std_logic;
    signal cnt_fence_sig    : std_logic;

begin

    ---------------------------------------------------------------------------
    -- IRQ pending = any unmasked interrupt
    ---------------------------------------------------------------------------
    irq_pending <= '1' when (intr_status and intr_enable) /= x"00000000"
                   else '0';
    irq <= irq_pending;

    ---------------------------------------------------------------------------
    -- Test sideband status outputs
    ---------------------------------------------------------------------------
    sm0_done_out  <= sm0_done_valid;
    copy_done_out <= copy_cmd_valid and copy_cmd_ready;
    fault_out     <= fault_agg_valid;

    -- Write-response consumers always ready (no back-pressure).
    -- Without this, the signal is undriven → logic-0 on FPGA →
    -- dma_arbiter stuck in ARB_WRITE_BRESP_FWD forever.
    arb_wr_bresp_rdy <= (others => '1');

    ---------------------------------------------------------------------------
    -- Concurrent record aggregation (GHDL synthesis workaround):
    -- Routing process drives decomposed fields; records built here.
    ---------------------------------------------------------------------------
    comp_cmd_header <= (opcode => comp_ch_opcode, engine => comp_ch_engine,
                        len_dw => comp_ch_len_dw, flags  => comp_ch_flags);
    fence_cmd_header <= (opcode => fence_ch_opcode, engine => fence_ch_engine,
                         len_dw => fence_ch_len_dw, flags  => fence_ch_flags);
    copy_cmd_header <= (opcode => copy_ch_opcode, engine => copy_ch_engine,
                        len_dw => copy_ch_len_dw, flags  => copy_ch_flags);
    gfx_cmd_header <= (opcode => gfx_ch_opcode, engine => gfx_ch_engine,
                       len_dw => gfx_ch_len_dw, flags  => gfx_ch_flags);
    fault_agg_entry <= (reason => fa_reason, engine => fa_engine,
                        vmid => fa_vmid, va => fa_va, info => fa_info);

    ---------------------------------------------------------------------------
    -- Debug: pipeline progress (sticky high-water mark, never decreases)
    -- 0=idle, 1=doorbell, 2=qm_grant, 3=cs_accept(CS_FETCH_HDR),
    -- 4=cs_dma_rd, 5=cmd_dispatched, 6=wg_dispatched, 7=sm0_done
    ---------------------------------------------------------------------------
    process(clk)
        variable prog : unsigned(3 downto 0) := x"0";
    begin
        if rising_edge(clk) then
            if rst = '1' then
                prog := x"0";
            else
                if sm0_done_valid = '1' and prog < 7 then
                    prog := x"7";
                elsif wg_valid = '1' and prog < 6 then
                    prog := x"6";
                elsif comp_cmd_valid = '1' and comp_cmd_ready = '1'
                      and prog < 5 then
                    prog := x"5";
                elsif cs_gfxc_cmd_valid = '1' and prog < 4 then
                    prog := x"4";
                elsif gfxc_grant_valid = '1' and prog < 2 then
                    prog := x"2";
                elsif db_wen = '1' and prog < 1 then
                    prog := x"1";
                end if;
            end if;
            dbg_progress <= std_logic_vector(prog);
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- MSI-X IRQ sources
    ---------------------------------------------------------------------------
    msi_irq_req(GPU_MSIX_VEC_CMD_DONE)  <= comp_cmd_valid and comp_cmd_ready;
    msi_irq_req(GPU_MSIX_VEC_FAULT)     <= fault_wr_irq;
    msi_irq_req(GPU_MSIX_VEC_FENCE)     <= fence_irq;
    msi_irq_req(GPU_MSIX_VEC_COPY_DONE) <= copy_cmd_valid and copy_cmd_ready;
    msi_irq_req(GPU_MSIX_VEC_VSYNC)     <= vsync_irq;
    msi_irq_req(GPU_MSIX_VEC_RENDERPASS_DONE) <= gfx_rp_done_pulse;

    -- Mirror MSI-X sources into legacy interrupt status register
    intr_status(GPU_MSIX_VEC_CMD_DONE)  <= comp_cmd_valid and comp_cmd_ready;
    intr_status(GPU_MSIX_VEC_FAULT)     <= fault_wr_irq;
    intr_status(GPU_MSIX_VEC_FENCE)     <= fence_irq;
    intr_status(GPU_MSIX_VEC_COPY_DONE) <= copy_cmd_valid and copy_cmd_ready;
    intr_status(GPU_MSIX_VEC_VSYNC)     <= vsync_irq;
    intr_status(GPU_MSIX_VEC_RENDERPASS_DONE) <= gfx_rp_done_pulse;
    intr_status(31 downto 6)            <= (others => '0');

    ---------------------------------------------------------------------------
    -- Doorbell write decode from BAR0 AXI write channel
    -- Doorbell range: 0x1000..0x107C (queue 0..31, 4 bytes each)
    ---------------------------------------------------------------------------
    process(clk)
        variable wr_addr    : unsigned(15 downto 0);
        variable cmd_addr_dw : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                db_wen   <= '0';
                db_addr  <= (others => '0');
                db_wdata <= (others => '0');
                db_snoop_done <= '0';
            else
                db_wen <= '0';  -- default: no write

                -- Clear snoop guard when write transaction completes
                if s_axi_out.bvalid = '1' and s_axi_in.bready = '1' then
                    db_snoop_done <= '0';
                end if;

                -- Priority 1: WRITE_MMIO command to doorbell range
                -- Payload: addr_dw=data(31:0), value=data(63:32)
                -- Doorbell DW range: 0x400..0x41F (byte 0x1000..0x107C)
                if mmiowr_cmd_valid = '1' then
                    cmd_addr_dw := unsigned(mmiowr_cmd_data(31 downto 0));
                    if cmd_addr_dw >= x"00000400"
                       and cmd_addr_dw < x"00000420" then
                        db_wen   <= '1';
                        db_addr  <= mmiowr_cmd_data(4 downto 0);
                        db_wdata <= mmiowr_cmd_data(63 downto 32);
                    end if;

                -- Priority 2: Snoop BAR0 AXI write (once per transaction)
                elsif s_axi_in.awvalid = '1' and s_axi_in.wvalid = '1'
                      and db_snoop_done = '0' then
                    wr_addr := unsigned(s_axi_in.awaddr(15 downto 0));
                    if wr_addr >= x"1000" and wr_addr < x"1080" then
                        db_wen   <= '1';
                        db_addr  <= s_axi_in.awaddr(6 downto 2);
                        db_wdata <= s_axi_in.wdata;
                        db_snoop_done <= '1';
                    end if;

                -- Priority 3: External test sideband
                elsif db_ext_wen = '1' then
                    db_wen   <= '1';
                    db_addr  <= db_ext_addr;
                    db_wdata <= db_ext_wdata;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Command Routing Muxes
    ---------------------------------------------------------------------------
    -- GFXC streamer: DISPATCH -> compute_frontend,
    --                SIGNAL/WAIT_FENCE -> fence_unit
    -- ASYNC_C streamer: same routing as GFXC
    -- COPY streamer: COPY/COPY_2D/FILL -> copy_engine,
    --                SIGNAL/WAIT_FENCE -> fence_unit
    ---------------------------------------------------------------------------

    -- Fence accepts from any streamer that has a SIGNAL_FENCE or WAIT_FENCE
    -- Priority: GFXC > ASYNC_C > COPY (combinational mux)
    -- GHDL synthesis workaround: process drives ONLY plain signals;
    -- record fields (comp_cmd_header etc.) aggregated via concurrent assigns.
    process(all)
        variable gfxc_is_fence  : boolean;
        variable async_is_fence : boolean;
        variable copy_is_fence  : boolean;
        -- Variables to break combinatorial loops (signal self-reference
        -- in ASYNC/COPY sections reading values set in GFXC section)
        variable v_comp_cmd_valid   : std_logic;
        variable v_fence_cmd_valid  : std_logic;
        variable v_tlbinv_cmd_valid : std_logic;
        variable v_mmiowr_cmd_valid : std_logic;
    begin
        gfxc_is_fence  := (cs_gfxc_cmd_valid = '1') and
                          (cs_gfxc_cmd_header.opcode = OPC_SIGNAL_FENCE or
                           cs_gfxc_cmd_header.opcode = OPC_WAIT_FENCE);
        async_is_fence := (cs_async_cmd_valid = '1') and
                          (cs_async_cmd_header.opcode = OPC_SIGNAL_FENCE or
                           cs_async_cmd_header.opcode = OPC_WAIT_FENCE);
        copy_is_fence  := (cs_copy_cmd_valid = '1') and
                          (cs_copy_cmd_header.opcode = OPC_SIGNAL_FENCE or
                           cs_copy_cmd_header.opcode = OPC_WAIT_FENCE);

        -- Default: fence not driven
        v_fence_cmd_valid := '0';
        fence_ch_opcode  <= (others => '0');
        fence_ch_engine  <= (others => '0');
        fence_ch_len_dw  <= (others => '0');
        fence_ch_flags   <= (others => '0');
        fence_cmd_data   <= (others => '0');

        -- Default: TLB_INV not driven
        v_tlbinv_cmd_valid := '0';
        tlbinv_cmd_data  <= (others => '0');

        -- Default: WRITE_MMIO not driven
        v_mmiowr_cmd_valid := '0';
        mmiowr_cmd_data  <= (others => '0');

        -- Default: cmd_ready back to streamers for fence path
        -- (non-fence paths handled below)
        cs_gfxc_cmd_ready  <= '0';
        cs_async_cmd_ready <= '0';
        cs_copy_cmd_ready  <= '0';

        -- Compute frontend from GFXC DISPATCH
        v_comp_cmd_valid := '0';
        comp_ch_opcode   <= (others => '0');
        comp_ch_engine   <= (others => '0');
        comp_ch_len_dw   <= (others => '0');
        comp_ch_flags    <= (others => '0');
        comp_cmd_data    <= (others => '0');

        -- Graphics frontend from GFXC BEGIN_RENDERPASS/DRAW/END_RENDERPASS
        gfx_cmd_valid    <= '0';
        gfx_ch_opcode    <= (others => '0');
        gfx_ch_engine    <= (others => '0');
        gfx_ch_len_dw    <= (others => '0');
        gfx_ch_flags     <= (others => '0');
        gfx_cmd_data     <= (others => '0');

        -- Copy engine from COPY streamer (non-fence)
        copy_cmd_valid   <= '0';
        copy_ch_opcode   <= (others => '0');
        copy_ch_engine   <= (others => '0');
        copy_ch_len_dw   <= (others => '0');
        copy_ch_flags    <= (others => '0');
        copy_cmd_data    <= (others => '0');

        -- ----------------------------------------------------------------
        -- GFXC routing
        -- ----------------------------------------------------------------
        if cs_gfxc_cmd_valid = '1' then
            if cs_gfxc_cmd_header.opcode = OPC_DISPATCH then
                v_comp_cmd_valid := '1';
                comp_ch_opcode   <= cs_gfxc_cmd_header.opcode;
                comp_ch_engine   <= cs_gfxc_cmd_header.engine;
                comp_ch_len_dw   <= cs_gfxc_cmd_header.len_dw;
                comp_ch_flags    <= cs_gfxc_cmd_header.flags;
                comp_cmd_data    <= cs_gfxc_cmd_data;
                cs_gfxc_cmd_ready <= comp_cmd_ready;
            elsif cs_gfxc_cmd_header.opcode = OPC_BEGIN_RENDERPASS or
                  cs_gfxc_cmd_header.opcode = OPC_DRAW or
                  cs_gfxc_cmd_header.opcode = OPC_END_RENDERPASS then
                gfx_cmd_valid    <= '1';
                gfx_ch_opcode    <= cs_gfxc_cmd_header.opcode;
                gfx_ch_engine    <= cs_gfxc_cmd_header.engine;
                gfx_ch_len_dw    <= cs_gfxc_cmd_header.len_dw;
                gfx_ch_flags     <= cs_gfxc_cmd_header.flags;
                gfx_cmd_data     <= cs_gfxc_cmd_data;
                cs_gfxc_cmd_ready <= gfx_cmd_ready;
            elsif gfxc_is_fence then
                v_fence_cmd_valid := '1';
                fence_ch_opcode  <= cs_gfxc_cmd_header.opcode;
                fence_ch_engine  <= cs_gfxc_cmd_header.engine;
                fence_ch_len_dw  <= cs_gfxc_cmd_header.len_dw;
                fence_ch_flags   <= cs_gfxc_cmd_header.flags;
                fence_cmd_data   <= cs_gfxc_cmd_data;
                cs_gfxc_cmd_ready <= fence_cmd_ready;
            elsif cs_gfxc_cmd_header.opcode = OPC_TLB_INV then
                v_tlbinv_cmd_valid := '1';
                tlbinv_cmd_data  <= cs_gfxc_cmd_data;
                cs_gfxc_cmd_ready <= tlbinv_cmd_ready;
            elsif cs_gfxc_cmd_header.opcode = OPC_WRITE_MMIO then
                v_mmiowr_cmd_valid := '1';
                mmiowr_cmd_data  <= cs_gfxc_cmd_data;
                cs_gfxc_cmd_ready <= mmiowr_cmd_ready;
            else
                -- Unknown opcode — consume and discard
                cs_gfxc_cmd_ready <= '1';
            end if;
        end if;

        -- ----------------------------------------------------------------
        -- ASYNC_C routing
        -- ----------------------------------------------------------------
        if cs_async_cmd_valid = '1' then
            if cs_async_cmd_header.opcode = OPC_DISPATCH then
                -- ASYNC_C can also dispatch compute, but only if GFXC
                -- isn't currently driving compute frontend
                if v_comp_cmd_valid = '0' then
                    v_comp_cmd_valid := '1';
                    comp_ch_opcode   <= cs_async_cmd_header.opcode;
                    comp_ch_engine   <= cs_async_cmd_header.engine;
                    comp_ch_len_dw   <= cs_async_cmd_header.len_dw;
                    comp_ch_flags    <= cs_async_cmd_header.flags;
                    comp_cmd_data    <= cs_async_cmd_data;
                    cs_async_cmd_ready <= comp_cmd_ready;
                end if;
                -- If GFXC is using compute, ASYNC stalls (cmd_ready stays '0')
            elsif async_is_fence then
                -- Only route to fence if GFXC isn't using it
                if v_fence_cmd_valid = '0' then
                    v_fence_cmd_valid := '1';
                    fence_ch_opcode  <= cs_async_cmd_header.opcode;
                    fence_ch_engine  <= cs_async_cmd_header.engine;
                    fence_ch_len_dw  <= cs_async_cmd_header.len_dw;
                    fence_ch_flags   <= cs_async_cmd_header.flags;
                    fence_cmd_data   <= cs_async_cmd_data;
                    cs_async_cmd_ready <= fence_cmd_ready;
                end if;
            elsif cs_async_cmd_header.opcode = OPC_TLB_INV then
                if v_tlbinv_cmd_valid = '0' then
                    v_tlbinv_cmd_valid := '1';
                    tlbinv_cmd_data  <= cs_async_cmd_data;
                    cs_async_cmd_ready <= tlbinv_cmd_ready;
                end if;
            elsif cs_async_cmd_header.opcode = OPC_WRITE_MMIO then
                if v_mmiowr_cmd_valid = '0' then
                    v_mmiowr_cmd_valid := '1';
                    mmiowr_cmd_data  <= cs_async_cmd_data;
                    cs_async_cmd_ready <= mmiowr_cmd_ready;
                end if;
            else
                cs_async_cmd_ready <= '1';
            end if;
        end if;

        -- ----------------------------------------------------------------
        -- COPY routing
        -- ----------------------------------------------------------------
        if cs_copy_cmd_valid = '1' then
            if cs_copy_cmd_header.opcode = OPC_COPY or
               cs_copy_cmd_header.opcode = OPC_COPY_2D or
               cs_copy_cmd_header.opcode = OPC_FILL then
                copy_cmd_valid   <= '1';
                copy_ch_opcode   <= cs_copy_cmd_header.opcode;
                copy_ch_engine   <= cs_copy_cmd_header.engine;
                copy_ch_len_dw   <= cs_copy_cmd_header.len_dw;
                copy_ch_flags    <= cs_copy_cmd_header.flags;
                copy_cmd_data    <= cs_copy_cmd_data;
                cs_copy_cmd_ready <= copy_cmd_ready;
            elsif copy_is_fence then
                if v_fence_cmd_valid = '0' then
                    v_fence_cmd_valid := '1';
                    fence_ch_opcode  <= cs_copy_cmd_header.opcode;
                    fence_ch_engine  <= cs_copy_cmd_header.engine;
                    fence_ch_len_dw  <= cs_copy_cmd_header.len_dw;
                    fence_ch_flags   <= cs_copy_cmd_header.flags;
                    fence_cmd_data   <= cs_copy_cmd_data;
                    cs_copy_cmd_ready <= fence_cmd_ready;
                end if;
            elsif cs_copy_cmd_header.opcode = OPC_TLB_INV then
                if v_tlbinv_cmd_valid = '0' then
                    v_tlbinv_cmd_valid := '1';
                    tlbinv_cmd_data  <= cs_copy_cmd_data;
                    cs_copy_cmd_ready <= tlbinv_cmd_ready;
                end if;
            elsif cs_copy_cmd_header.opcode = OPC_WRITE_MMIO then
                if v_mmiowr_cmd_valid = '0' then
                    v_mmiowr_cmd_valid := '1';
                    mmiowr_cmd_data  <= cs_copy_cmd_data;
                    cs_copy_cmd_ready <= mmiowr_cmd_ready;
                end if;
            else
                cs_copy_cmd_ready <= '1';
            end if;
        end if;

        -- Drive output signals from variables
        comp_cmd_valid   <= v_comp_cmd_valid;
        fence_cmd_valid  <= v_fence_cmd_valid;
        tlbinv_cmd_valid <= v_tlbinv_cmd_valid;
        mmiowr_cmd_valid <= v_mmiowr_cmd_valid;
    end process;

    ---------------------------------------------------------------------------
    -- Merge compute + gfx workgroup outputs (priority: compute > gfx)
    ---------------------------------------------------------------------------
    merged_wg_valid <= wg_valid or gfx_wg_valid;
    merged_wg_desc  <= wg_desc when wg_valid = '1' else gfx_wg_desc;
    wg_ready        <= merged_wg_ready when wg_valid = '1' else '0';
    gfx_wg_ready    <= merged_wg_ready when wg_valid = '0' else '0';

    ---------------------------------------------------------------------------
    -- Workgroup dispatch to SM cluster(s)
    ---------------------------------------------------------------------------
    gen_sm_dispatch_multi : if G_NUM_SM > 1 generate
        -- Round-robin dispatch to SM0/SM1
        sm0_wg_valid <= merged_wg_valid and (not sm_rr);
        sm0_wg_desc  <= merged_wg_desc;
        sm1_wg_valid <= merged_wg_valid and sm_rr;
        sm1_wg_desc  <= merged_wg_desc;

        merged_wg_ready <= sm0_wg_ready when sm_rr = '0' else sm1_wg_ready;

        process(clk)
        begin
            if rising_edge(clk) then
                if rst = '1' then
                    sm_rr <= '0';
                else
                    if merged_wg_valid = '1' and merged_wg_ready = '1' then
                        sm_rr <= not sm_rr;
                    end if;
                end if;
            end if;
        end process;
    end generate;

    gen_sm_dispatch_single : if G_NUM_SM = 1 generate
        -- All workgroups go to SM0
        sm0_wg_valid    <= merged_wg_valid;
        sm0_wg_desc     <= merged_wg_desc;
        merged_wg_ready <= sm0_wg_ready;
        sm1_wg_valid    <= '0';
        sm1_wg_desc     <= WORKGROUP_DESC_INIT;
        sm_rr           <= '0';
    end generate;

    ---------------------------------------------------------------------------
    -- Fault aggregation: merge fault sources into fault_ring_writer
    -- Priority: fence > compute_fe > SM0 > SM1 > walker
    ---------------------------------------------------------------------------
    -- GHDL synthesis workaround: process drives decomposed fields only;
    -- fault_agg_entry record aggregated via concurrent assignment above.
    process(all)
    begin
        fault_agg_valid <= '0';
        fa_reason       <= (others => '0');
        fa_engine       <= (others => '0');
        fa_vmid         <= (others => '0');
        fa_va           <= (others => '0');
        fa_info         <= (others => '0');

        if fence_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= fence_fault_reason;
            fa_engine       <= x"00" & ENGINE_GFXC;
            fa_va           <= fence_fault_va;
        elsif copy_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= copy_fault_entry.reason;
            fa_engine       <= copy_fault_entry.engine;
            fa_vmid         <= copy_fault_entry.vmid;
            fa_va           <= copy_fault_entry.va;
            fa_info         <= copy_fault_entry.info;
        elsif comp_fe_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= comp_fe_fault_reason;
            fa_engine       <= x"00" & ENGINE_GFXC;
        elsif gfx_fe_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= gfx_fe_fault_reason;
            fa_engine       <= x"00" & ENGINE_GFXC;
        elsif sm0_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= sm0_fault_reason;
            fa_engine       <= x"00" & ENGINE_GFXC;
        elsif sm1_fault_valid = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= sm1_fault_reason;
            fa_engine       <= x"00" & ENGINE_GFXC;
        elsif walker_resp.valid = '1' and walker_resp.fault = '1' then
            fault_agg_valid <= '1';
            fa_reason       <= walker_resp.fault_reason;
            fa_vmid         <= x"000" & walker_resp.vmid;
            fa_va           <= walker_resp.va;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- TLB_INV and WRITE_MMIO: single-cycle commands, always ready
    ---------------------------------------------------------------------------
    tlbinv_cmd_ready <= '1';
    mmiowr_cmd_ready <= '1';

    -- Combined TLB invalidation: MMIO pulse OR command-driven
    tlb_inv_combined <= tlb_inv_pulse or tlbinv_cmd_valid;

    -- TLB_INV mode decode from command data:
    --   Payload: vmid=data(31:0), va_lo=data(63:32), va_hi=data(95:64)
    --   va != 0 → INV_BY_VA; vmid != 0 → INV_BY_VMID; else INV_GLOBAL
    tlb_inv_mode_comb <=
        INV_BY_VA   when tlbinv_cmd_valid = '1' and
                         tlbinv_cmd_data(95 downto 32) /= x"0000000000000000" else
        INV_BY_VMID when tlbinv_cmd_valid = '1' and
                         tlbinv_cmd_data(31 downto 0) /= x"00000000" else
        INV_GLOBAL;

    tlb_inv_vmid_comb <=
        tlbinv_cmd_data(3 downto 0) when tlbinv_cmd_valid = '1' else
        (others => '0');

    tlb_inv_va_comb(31 downto 0) <=
        tlbinv_cmd_data(63 downto 32) when tlbinv_cmd_valid = '1' else
        (others => '0');
    tlb_inv_va_comb(63 downto 32) <=
        tlbinv_cmd_data(95 downto 64) when tlbinv_cmd_valid = '1' else
        (others => '0');

    ---------------------------------------------------------------------------
    -- Perf counter pulse derivation
    ---------------------------------------------------------------------------
    cnt_dispatch  <= comp_cmd_valid and comp_cmd_ready;
    cnt_wave_done <= sm0_done_valid or sm1_done_valid;
    cnt_fence_sig <= fence_irq;

    ---------------------------------------------------------------------------
    -- PCI Configuration Space
    ---------------------------------------------------------------------------
    u_pci_cfg : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID        => x"1234",
            G_DEVICE_ID        => x"0200",
            G_REVISION         => x"01",
            G_CLASS_CODE       => x"030200",
            G_SUBSYS_VENDOR    => x"1234",
            G_SUBSYS_ID        => x"0001",
            G_BAR0_MASK        => x"FFFF0000",
            G_BAR0_IS_64BIT    => true,
            G_NUM_MSIX_VECTORS => GPU_MSIX_NUM_VECTORS,
            G_MSIX_CAP_OFFSET  => 16#50#,
            G_MSIX_NEXT_CAP    => 16#60#,
            G_MSIX_TABLE_OFFSET => 16#2000#,
            G_MSIX_PBA_OFFSET  => 16#3000#,
            G_HAS_PM_CAP       => true,
            G_PM_CAP_OFFSET    => 16#60#,
            G_CAP_PTR          => 16#50#
        )
        port map (
            clk            => clk,
            rst            => rst,
            cfg_addr       => cfg_addr,
            cfg_wdata      => cfg_wdata,
            cfg_wen        => cfg_wen,
            cfg_ren        => cfg_ren,
            cfg_be         => cfg_be,
            cfg_rdata      => cfg_rdata,
            bar0_base      => bar0_base,
            bar0_enabled   => bar0_enabled,
            bar2_base      => open,
            bar2_enabled   => open,
            cmd_mem_en     => open,
            bus_master_en  => bus_master_en,
            intx_disable   => open,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            irq_pending    => irq_pending
        );

    ---------------------------------------------------------------------------
    -- BAR0 MMIO Registers
    ---------------------------------------------------------------------------
    u_bar0 : entity work.bar0_mmio
        port map (
            clk            => clk,
            rst            => rst,
            s_axi_in       => s_axi_in,
            s_axi_out      => s_axi_out,
            ctx_table_base => ctx_table_base,
            ctx_table_size => ctx_table_size,
            intr_enable    => intr_enable,
            intr_status_in => intr_status,
            tlb_inv_pulse  => tlb_inv_pulse,
            intr_clear     => open,
            scanout_enable   => scanout_enable,
            scanout_fb_base  => scanout_fb_base,
            scanout_fb_stride=> scanout_fb_stride,
            scanout_h_active => scanout_h_active,
            scanout_h_fp     => scanout_h_fp,
            scanout_h_sync   => scanout_h_sync,
            scanout_h_bp     => scanout_h_bp,
            scanout_v_active => scanout_v_active,
            scanout_v_fp     => scanout_v_fp,
            scanout_v_sync   => scanout_v_sync,
            scanout_v_bp     => scanout_v_bp,
            gfx_perf_tris    => (others => '0'),
            gfx_perf_frags   => (others => '0'),
            gfx_perf_pix     => (others => '0'),
            gfx_status       => (others => '0')
        );

    ---------------------------------------------------------------------------
    -- MSI-X Interrupt Engine
    ---------------------------------------------------------------------------
    u_msi : entity work.msix_engine
        generic map (
            NUM_VECTORS => GPU_MSIX_NUM_VECTORS
        )
        port map (
            clk            => clk,
            rst            => rst,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            tbl_addr       => msi_tbl_addr,
            tbl_wr_en      => msi_tbl_wr_en,
            tbl_wr_data    => msi_tbl_wr_data,
            tbl_rd_data    => open,
            pba_rd_data    => open,
            irq_req        => msi_irq_req,
            irq_ack        => open,
            m_axi_out      => msi_axi_out,
            m_axi_in       => msi_axi_in
        );

    ---------------------------------------------------------------------------
    -- Doorbell Register File
    ---------------------------------------------------------------------------
    u_doorbells : entity work.gpu_doorbells
        port map (
            clk       => clk,
            rst       => rst,
            db_addr   => db_addr,
            db_wdata  => db_wdata,
            db_wen    => db_wen,
            db_seq    => db_seq,
            db_update => db_update
        );

    ---------------------------------------------------------------------------
    -- Queue Manager
    ---------------------------------------------------------------------------
    u_queue_mgr : entity work.queue_manager
        port map (
            clk              => clk,
            rst              => rst,
            load_qid         => qm_load_qid,
            load_desc        => qm_load_desc,
            load_valid       => qm_load_valid,
            db_update        => db_update,
            db_seq           => db_seq,
            -- GFXC grant
            gfxc_grant_valid => gfxc_grant_valid,
            gfxc_grant_qid   => gfxc_grant_qid,
            gfxc_grant_base  => gfxc_grant_base,
            gfxc_grant_size  => gfxc_grant_size,
            gfxc_grant_rptr  => gfxc_grant_rptr,
            gfxc_grant_wptr  => gfxc_grant_wptr,
            gfxc_accept      => gfxc_accept,
            gfxc_release     => gfxc_release,
            gfxc_new_rptr    => gfxc_new_rptr,
            -- ASYNC_C grant
            async_grant_valid => async_grant_valid,
            async_grant_qid   => async_grant_qid,
            async_grant_base  => async_grant_base,
            async_grant_size  => async_grant_size,
            async_grant_rptr  => async_grant_rptr,
            async_grant_wptr  => async_grant_wptr,
            async_accept      => async_accept,
            async_release     => async_release,
            async_new_rptr    => async_new_rptr,
            -- COPY grant
            copy_grant_valid => copy_grant_valid,
            copy_grant_qid   => copy_grant_qid,
            copy_grant_base  => copy_grant_base,
            copy_grant_size  => copy_grant_size,
            copy_grant_rptr  => copy_grant_rptr,
            copy_grant_wptr  => copy_grant_wptr,
            copy_accept      => copy_accept,
            copy_release     => copy_release,
            copy_new_rptr    => copy_new_rptr
        );

    ---------------------------------------------------------------------------
    -- Command Streamer: GFXC
    ---------------------------------------------------------------------------
    u_cs_gfxc : entity work.cmd_streamer
        generic map (
            ENGINE_ID => ENGINE_GFXC
        )
        port map (
            clk             => clk,
            rst             => rst,
            queue_valid     => gfxc_grant_valid,
            queue_qid       => gfxc_grant_qid,
            queue_ring_base => gfxc_grant_base,
            queue_ring_size => gfxc_grant_size,
            queue_rptr      => gfxc_grant_rptr,
            queue_wptr      => gfxc_grant_wptr,
            queue_accept    => gfxc_accept,
            queue_release   => gfxc_release,
            queue_new_rptr  => gfxc_new_rptr,
            dma_rd_req      => arb_rd_req(RD_CH_CS_GFXC),
            dma_rd_resp     => arb_rd_resp(RD_CH_CS_GFXC),
            cmd_valid       => cs_gfxc_cmd_valid,
            cmd_header      => cs_gfxc_cmd_header,
            cmd_data        => cs_gfxc_cmd_data,
            cmd_ready       => cs_gfxc_cmd_ready
        );

    ---------------------------------------------------------------------------
    -- Command Streamer: ASYNC_C
    ---------------------------------------------------------------------------
    u_cs_async : entity work.cmd_streamer
        generic map (
            ENGINE_ID => ENGINE_ASYNC_C
        )
        port map (
            clk             => clk,
            rst             => rst,
            queue_valid     => async_grant_valid,
            queue_qid       => async_grant_qid,
            queue_ring_base => async_grant_base,
            queue_ring_size => async_grant_size,
            queue_rptr      => async_grant_rptr,
            queue_wptr      => async_grant_wptr,
            queue_accept    => async_accept,
            queue_release   => async_release,
            queue_new_rptr  => async_new_rptr,
            dma_rd_req      => arb_rd_req(RD_CH_CS_ASYNC),
            dma_rd_resp     => arb_rd_resp(RD_CH_CS_ASYNC),
            cmd_valid       => cs_async_cmd_valid,
            cmd_header      => cs_async_cmd_header,
            cmd_data        => cs_async_cmd_data,
            cmd_ready       => cs_async_cmd_ready
        );

    ---------------------------------------------------------------------------
    -- Command Streamer: COPY
    ---------------------------------------------------------------------------
    u_cs_copy : entity work.cmd_streamer
        generic map (
            ENGINE_ID => ENGINE_COPY
        )
        port map (
            clk             => clk,
            rst             => rst,
            queue_valid     => copy_grant_valid,
            queue_qid       => copy_grant_qid,
            queue_ring_base => copy_grant_base,
            queue_ring_size => copy_grant_size,
            queue_rptr      => copy_grant_rptr,
            queue_wptr      => copy_grant_wptr,
            queue_accept    => copy_accept,
            queue_release   => copy_release,
            queue_new_rptr  => copy_new_rptr,
            dma_rd_req      => arb_rd_req(RD_CH_CS_COPY),
            dma_rd_resp     => arb_rd_resp(RD_CH_CS_COPY),
            cmd_valid       => cs_copy_cmd_valid,
            cmd_header      => cs_copy_cmd_header,
            cmd_data        => cs_copy_cmd_data,
            cmd_ready       => cs_copy_cmd_ready
        );

    ---------------------------------------------------------------------------
    -- Fence Unit
    ---------------------------------------------------------------------------
    u_fence : entity work.fence_unit
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => fence_cmd_valid,
            cmd_header   => fence_cmd_header,
            cmd_data     => fence_cmd_data,
            cmd_ready    => fence_cmd_ready,
            dma_wr_req   => arb_wr_req(WR_CH_FENCE),
            dma_wr_data  => arb_wr_data(WR_CH_FENCE),
            dma_wr_resp  => arb_wr_resp(WR_CH_FENCE),
            dma_rd_req   => arb_rd_req(RD_CH_FENCE),
            dma_rd_resp  => arb_rd_resp(RD_CH_FENCE),
            irq_fence    => fence_irq,
            fault_valid  => fence_fault_valid,
            fault_va     => fence_fault_va,
            fault_reason => fence_fault_reason
        );

    ---------------------------------------------------------------------------
    -- Copy Engine
    ---------------------------------------------------------------------------
    u_copy : entity work.copy_engine
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => copy_cmd_valid,
            cmd_header   => copy_cmd_header,
            cmd_data     => copy_cmd_data,
            cmd_ready    => copy_cmd_ready,
            dma_rd_req      => arb_rd_req(RD_CH_COPY_ENG),
            dma_rd_resp     => arb_rd_resp(RD_CH_COPY_ENG),
            dma_rd_data_rdy => copy_rd_data_rdy,
            dma_wr_req      => arb_wr_req(WR_CH_COPY_ENG),
            dma_wr_data  => arb_wr_data(WR_CH_COPY_ENG),
            dma_wr_resp  => arb_wr_resp(WR_CH_COPY_ENG),
            fault_valid  => copy_fault_valid,
            fault_entry  => copy_fault_entry
        );

    ---------------------------------------------------------------------------
    -- Compute Frontend
    ---------------------------------------------------------------------------
    u_compute_fe : entity work.compute_frontend
        generic map (
            G_LANES      => G_LANES,
            G_MAX_REGS   => G_REGS,
            G_SHARED_MEM => G_SHARED_MEM
        )
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => comp_cmd_valid,
            cmd_header   => comp_cmd_header,
            cmd_data     => comp_cmd_data,
            cmd_ready    => comp_cmd_ready,
            dma_rd_req   => arb_rd_req(RD_CH_COMP_FE),
            dma_rd_resp  => arb_rd_resp(RD_CH_COMP_FE),
            wg_valid     => wg_valid,
            wg_desc      => wg_desc,
            wg_ready     => wg_ready,
            fault_valid  => comp_fe_fault_valid,
            fault_reason => comp_fe_fault_reason,
            busy         => open
        );

    ---------------------------------------------------------------------------
    -- Graphics Frontend + Scanout (excluded when G_ENABLE_GFX = false)
    ---------------------------------------------------------------------------
    gen_gfx : if G_ENABLE_GFX generate
        u_gfx_fe : entity work.gfx_frontend
            port map (
                clk          => clk,
                rst          => rst,
                cmd_valid    => gfx_cmd_valid,
                cmd_header   => gfx_cmd_header,
                cmd_data     => gfx_cmd_data,
                cmd_ready    => gfx_cmd_ready,
                dma_rd_req   => arb_rd_req(RD_CH_GFX_FE),
                dma_rd_resp  => arb_rd_resp(RD_CH_GFX_FE),
                dma_wr_req   => arb_wr_req(WR_CH_GFX_FE),
                dma_wr_data  => arb_wr_data(WR_CH_GFX_FE),
                dma_wr_resp  => arb_wr_resp(WR_CH_GFX_FE),
                wg_valid     => gfx_wg_valid,
                wg_desc      => gfx_wg_desc,
                wg_ready     => gfx_wg_ready,
                fault_valid  => gfx_fe_fault_valid,
                fault_reason => gfx_fe_fault_reason,
                busy         => open,
                rp_done_pulse=> gfx_rp_done_pulse
            );

        u_scanout : entity work.gfx_scanout
            port map (
                core_clk      => clk,
                core_rst      => rst,
                enable        => scanout_enable,
                fb_base       => scanout_fb_base,
                fb_stride     => scanout_fb_stride,
                h_active      => scanout_h_active,
                h_front_porch => scanout_h_fp,
                h_sync_width  => scanout_h_sync,
                h_back_porch  => scanout_h_bp,
                v_active      => scanout_v_active,
                v_front_porch => scanout_v_fp,
                v_sync_width  => scanout_v_sync,
                v_back_porch  => scanout_v_bp,
                dma_rd_req      => arb_rd_req(RD_CH_SCANOUT),
                dma_rd_resp     => arb_rd_resp(RD_CH_SCANOUT),
                dma_rd_data_rdy => arb_rd_data_rdy(RD_CH_SCANOUT),
                pixel_clk     => pixel_clk,
                pixel_rst     => pixel_rst,
                vid_hsync     => vid_hsync,
                vid_vsync     => vid_vsync,
                vid_active    => vid_active,
                vid_pixel     => vid_pixel,
                vsync_irq     => vsync_irq
            );
    end generate;

    gen_no_gfx : if not G_ENABLE_GFX generate
        gfx_cmd_ready       <= '1';
        gfx_wg_valid        <= '0';
        gfx_wg_desc         <= WORKGROUP_DESC_INIT;
        gfx_fe_fault_valid  <= '0';
        gfx_fe_fault_reason <= (others => '0');
        gfx_rp_done_pulse   <= '0';
        vid_hsync           <= '0';
        vid_vsync           <= '0';
        vid_active          <= '0';
        vid_pixel           <= (others => '0');
        vsync_irq           <= '0';
        -- Explicit DMA channel tie-offs (GHDL synthesis safety)
        arb_rd_req(RD_CH_GFX_FE)  <= DMA_RD_REQ_INIT;
        arb_rd_req(RD_CH_SCANOUT) <= DMA_RD_REQ_INIT;
        arb_wr_req(WR_CH_GFX_FE)  <= DMA_WR_REQ_INIT;
        arb_wr_data(WR_CH_GFX_FE) <= DMA_WR_DATA_INIT;
    end generate;

    ---------------------------------------------------------------------------
    -- SM Cluster 0
    ---------------------------------------------------------------------------
    u_sm0 : entity work.sm_cluster
        generic map (
            G_LANES      => G_LANES,
            G_WAVES      => G_WAVES,
            G_REGS       => G_REGS,
            G_SHARED_MEM => G_SHARED_MEM
        )
        port map (
            clk          => clk,
            rst          => rst,
            wg_valid     => sm0_wg_valid,
            wg_desc      => sm0_wg_desc,
            wg_ready     => sm0_wg_ready,
            dma_rd_req   => arb_rd_req(RD_CH_SM0),
            dma_rd_resp  => arb_rd_resp(RD_CH_SM0),
            dma_wr_req   => arb_wr_req(WR_CH_SM0),
            dma_wr_data  => arb_wr_data(WR_CH_SM0),
            dma_wr_resp  => arb_wr_resp(WR_CH_SM0),
            done_valid   => sm0_done_valid,
            done_wg_id_x => open,
            done_wg_id_y => open,
            done_wg_id_z => open,
            fault_valid  => sm0_fault_valid,
            fault_reason => sm0_fault_reason,
            busy         => open,
            dbg_state    => sm0_dbg_state
        );

    ---------------------------------------------------------------------------
    -- SM Cluster 1 (only instantiated when G_NUM_SM > 1)
    ---------------------------------------------------------------------------
    gen_sm1 : if G_NUM_SM > 1 generate
        u_sm1 : entity work.sm_cluster
            generic map (
                G_LANES      => G_LANES,
                G_WAVES      => G_WAVES,
                G_REGS       => G_REGS,
                G_SHARED_MEM => G_SHARED_MEM
            )
            port map (
                clk          => clk,
                rst          => rst,
                wg_valid     => sm1_wg_valid,
                wg_desc      => sm1_wg_desc,
                wg_ready     => sm1_wg_ready,
                dma_rd_req   => arb_rd_req(RD_CH_SM1),
                dma_rd_resp  => arb_rd_resp(RD_CH_SM1),
                dma_wr_req   => arb_wr_req(WR_CH_SM1),
                dma_wr_data  => arb_wr_data(WR_CH_SM1),
                dma_wr_resp  => arb_wr_resp(WR_CH_SM1),
                done_valid   => sm1_done_valid,
                done_wg_id_x => open,
                done_wg_id_y => open,
                done_wg_id_z => open,
                fault_valid  => sm1_fault_valid,
                fault_reason => sm1_fault_reason,
                busy         => open,
                dbg_state    => open
            );
    end generate;

    gen_no_sm1 : if G_NUM_SM = 1 generate
        sm1_wg_ready     <= '0';
        sm1_done_valid   <= '0';
        sm1_fault_valid  <= '0';
        sm1_fault_reason <= (others => '0');
        arb_rd_req(RD_CH_SM1)  <= DMA_RD_REQ_INIT;
        arb_wr_req(WR_CH_SM1)  <= DMA_WR_REQ_INIT;
        arb_wr_data(WR_CH_SM1) <= DMA_WR_DATA_INIT;
    end generate;

    ---------------------------------------------------------------------------
    -- VM Page Walker (shared)
    ---------------------------------------------------------------------------
    u_walker : entity work.vm_walker
        port map (
            clk         => clk,
            rst         => rst,
            req         => walker_req,
            req_ready   => open,
            resp        => walker_resp,
            dma_rd_req  => arb_rd_req(RD_CH_VM_WALK),
            dma_rd_resp => arb_rd_resp(RD_CH_VM_WALK)
        );

    ---------------------------------------------------------------------------
    -- VM TLB (instantiated but not yet in critical data path)
    ---------------------------------------------------------------------------
    u_tlb : entity work.vm_tlb
        generic map (
            NUM_ENTRIES => 32
        )
        port map (
            clk        => clk,
            rst        => rst,
            -- Lookup: stub idle (TLB not yet in critical data path)
            req        => TLB_REQ_INIT,
            resp       => open,
            -- Fill: from walker on successful walk
            fill_valid => walker_resp.valid and walker_resp.hit and (not walker_resp.fault),
            fill_vmid  => walker_resp.vmid,
            fill_vpn   => walker_resp.va(47 downto 12),
            fill_ppn   => walker_resp.pa(51 downto 12),
            fill_perms => "11111",
            -- Invalidation: combined MMIO pulse + command-driven
            inv_valid  => tlb_inv_combined,
            inv_mode   => tlb_inv_mode_comb,
            inv_vmid   => tlb_inv_vmid_comb,
            inv_va     => tlb_inv_va_comb
        );

    ---------------------------------------------------------------------------
    -- Fault Ring Writer
    ---------------------------------------------------------------------------
    u_fault_wr : entity work.fault_ring_writer
        port map (
            clk             => clk,
            rst             => rst,
            fault_valid     => fault_agg_valid,
            fault_entry     => fault_agg_entry,
            -- Use ctx_table_base as placeholder fault ring base
            fault_ring_base => ctx_table_base,
            fault_ring_size => x"00001000",  -- 4KB placeholder ring
            dma_wr_req      => arb_wr_req(WR_CH_FAULT_WR),
            dma_wr_data     => arb_wr_data(WR_CH_FAULT_WR),
            dma_wr_resp     => arb_wr_resp(WR_CH_FAULT_WR),
            irq_fault       => fault_wr_irq
        );

    ---------------------------------------------------------------------------
    -- Debug Trace + Performance Counters
    ---------------------------------------------------------------------------
    u_debug : entity work.debug_trace
        port map (
            clk              => clk,
            rst              => rst,
            -- MMIO control (stub: disabled, no ring configured)
            ctrl_enable      => '0',
            ctrl_ring_base   => (others => '0'),
            ctrl_ring_size   => (others => '0'),
            -- Trace event input (stub idle)
            evt_valid        => '0',
            evt_vmid         => (others => '0'),
            evt_engine       => (others => '0'),
            evt_pc           => (others => '0'),
            evt_opcode       => (others => '0'),
            -- Performance counter pulses
            cnt_cycle        => '1',  -- free-running cycle counter
            cnt_dispatch     => cnt_dispatch,
            cnt_wave_done    => cnt_wave_done,
            cnt_stall        => '0',  -- TODO: wire stall detection
            cnt_fence_sig    => cnt_fence_sig,
            -- Perf counter reads (not yet wired to MMIO readback)
            perf_cycles      => open,
            perf_dispatches  => open,
            perf_waves_done  => open,
            perf_stalls      => open,
            perf_fences      => open,
            -- DMA write channel
            dma_wr_req       => arb_wr_req(WR_CH_DEBUG),
            dma_wr_data      => arb_wr_data(WR_CH_DEBUG),
            dma_wr_resp      => arb_wr_resp(WR_CH_DEBUG),
            -- Debug knobs (stub disabled)
            knob_single_sm   => '0',
            knob_single_wave => '0',
            knob_no_diverge  => '0',
            -- Status
            busy             => open
        );

    ---------------------------------------------------------------------------
    -- DMA Arbiter: read data backpressure wiring
    ---------------------------------------------------------------------------
    arb_rd_data_rdy <= (RD_CH_COPY_ENG => copy_rd_data_rdy,
                        others          => '1');

    ---------------------------------------------------------------------------
    -- DMA Arbiter: 11 read channels, 7 write channels → single AXI4-128 master
    ---------------------------------------------------------------------------
    u_dma_arb : entity work.dma_arbiter
        generic map (
            G_NUM_RD_CH   => NUM_RD_CH,
            G_NUM_WR_CH   => NUM_WR_CH,
            G_ROUND_ROBIN => true
        )
        port map (
            clk           => clk,
            rst           => rst,
            rd_req        => arb_rd_req,
            rd_resp       => arb_rd_resp,
            rd_data_ready => arb_rd_data_rdy,
            wr_req        => arb_wr_req,
            wr_data       => arb_wr_data,
            wr_resp       => arb_wr_resp,
            wr_bresp_ready => arb_wr_bresp_rdy,
            m_axi_out     => m_axi_out,
            m_axi_in      => m_axi_in,
            axi_error     => open
        );

end architecture rtl;
