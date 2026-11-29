-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_cluster.vhd
-- Standard: VHDL-2008
-- Streaming multiprocessor cluster: integrates scheduler, wave state,
-- regfile, decode, ALU, predicate, LSU, shared memory, barrier, coalescer,
-- and atomics into a complete SM pipeline.
-- Accepts workgroup descriptors, fetches instructions via DMA, executes
-- them on 16-lane SIMD datapath, and signals workgroup completion.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;
use work.safe_numeric_pkg.all;

entity sm_cluster is
    generic (
        G_LANES        : positive := GPU_LANES;
        G_WAVES        : positive := GPU_WAVE_SLOTS;
        G_REGS         : positive := GPU_MAX_REGS;
        G_SHARED_MEM   : positive := GPU_SHARED_MEM_SIZE;
        G_ENABLE_FLOAT : boolean := true
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Workgroup input (from compute_frontend)
        wg_valid     : in  std_logic;
        wg_desc      : in  workgroup_desc_t;
        wg_ready     : out std_logic;

        -- DMA read channel (ifetch + LSU)
        dma_rd_req   : out dma_rd_req_t;
        dma_rd_resp  : in  dma_rd_resp_t;

        -- DMA write channel (LSU writes)
        dma_wr_req   : out dma_wr_req_t;
        dma_wr_data  : out dma_wr_data_t;
        dma_wr_resp  : in  dma_wr_resp_t;

        -- Workgroup completion
        done_valid   : out std_logic;
        done_wg_id_x : out std_logic_vector(15 downto 0);
        done_wg_id_y : out std_logic_vector(15 downto 0);
        done_wg_id_z : out std_logic_vector(15 downto 0);

        -- Fault output
        fault_valid  : out std_logic;
        fault_reason : out std_logic_vector(31 downto 0);

        -- Status
        busy         : out std_logic;

        -- Debug: pipeline state (for FPGA instrumentation)
        dbg_state    : out std_logic_vector(4 downto 0)
    );
end entity sm_cluster;

architecture rtl of sm_cluster is

    ---------------------------------------------------------------------------
    -- Constants
    ---------------------------------------------------------------------------
    constant NUM_LANES : positive := G_LANES;
    constant NUM_WAVES : positive := G_WAVES;
    constant NUM_REGS  : positive := G_REGS;

    ---------------------------------------------------------------------------
    -- Pipeline state machine
    ---------------------------------------------------------------------------
    type pipe_state_t is (
        ST_IDLE,
        ST_INIT_WAVES,
        ST_FETCH_REQ,
        ST_FETCH_DATA,
        ST_DECODE,
        ST_REG_READ,
        ST_EXECUTE,
        ST_WRITEBACK,
        ST_LSU_WAIT,
        ST_SMEM_WAIT,
        ST_ATOM_READ_RD,
        ST_ATOM_WAIT,
        ST_FLOAT_WAIT,
        ST_BRANCH,
        ST_BRANCH_EVAL,
        ST_RETIRE,
        ST_DONE,
        ST_FAULT
    );
    signal state : pipe_state_t := ST_IDLE;

    ---------------------------------------------------------------------------
    -- Latched workgroup descriptor (decomposed — GHDL synthesis workaround:
    -- driving a record + plain signals from one process corrupts FPGA output)
    ---------------------------------------------------------------------------
    signal lw_wg_id_x      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_wg_id_y      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_wg_id_z      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_kernel_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal lw_param_addr   : std_logic_vector(63 downto 0) := (others => '0');
    signal lw_desc_root    : std_logic_vector(31 downto 0) := (others => '0');
    signal lw_group_x      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_group_y      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_group_z      : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_max_regs     : std_logic_vector(5 downto 0)  := (others => '0');
    signal lw_shared_bytes : std_logic_vector(15 downto 0) := (others => '0');
    signal lw_entry_pc     : std_logic_vector(31 downto 0) := (others => '0');
    signal lw_num_waves    : std_logic_vector(3 downto 0)  := (others => '0');
    signal lw_shader_type  : std_logic_vector(1 downto 0)  := (others => '0');

    ---------------------------------------------------------------------------
    -- Wave tracking
    ---------------------------------------------------------------------------
    signal waves_active  : unsigned(4 downto 0) := (others => '0');
    signal cur_wave      : unsigned(3 downto 0) := (others => '0');
    signal wave_init_cnt : unsigned(3 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Current instruction state
    ---------------------------------------------------------------------------
    signal cur_pc    : unsigned(31 downto 0) := (others => '0');
    signal cur_inst  : std_logic_vector(31 downto 0) := (others => '0');
    signal cur_exec  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '1');

    ---------------------------------------------------------------------------
    -- Wave PCs
    ---------------------------------------------------------------------------
    type pc_array_t is array (0 to NUM_WAVES-1) of unsigned(31 downto 0);
    signal wave_pcs : pc_array_t := (others => (others => '0'));
    signal wave_valid_mask : std_logic_vector(NUM_WAVES-1 downto 0) := (others => '0');
    signal wave_exec_masks : std_logic_vector(NUM_WAVES*NUM_LANES-1 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Decoder signals
    ---------------------------------------------------------------------------
    signal dec_inst       : std_logic_vector(31 downto 0) := (others => '0');
    signal dec_inst_valid : std_logic := '0';
    signal dec_valid      : std_logic;
    signal dec_opc_class  : std_logic_vector(3 downto 0);
    signal dec_alu_op     : std_logic_vector(7 downto 0);
    signal dec_rd_idx     : std_logic_vector(5 downto 0);
    signal dec_ra_idx     : std_logic_vector(5 downto 0);
    signal dec_rb_idx     : std_logic_vector(5 downto 0);
    signal dec_subop      : std_logic_vector(5 downto 0);
    signal dec_imm12      : std_logic_vector(11 downto 0);
    signal dec_imm18      : std_logic_vector(17 downto 0);
    signal dec_is_imm     : std_logic;
    signal dec_mem_op     : std_logic;
    signal dec_is_store   : std_logic;
    signal dec_branch_op  : std_logic;
    signal dec_pred_op    : std_logic;
    signal dec_sreg_op    : std_logic;
    signal dec_shared_op  : std_logic;
    signal dec_atomic_op  : std_logic;
    signal dec_barrier_op : std_logic;
    signal dec_fence_op   : std_logic;
    signal dec_is_ret     : std_logic;
    signal dec_illegal    : std_logic;

    ---------------------------------------------------------------------------
    -- ALU signals
    ---------------------------------------------------------------------------
    signal alu_result    : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal alu_cmp_result: std_logic_vector(NUM_LANES-1 downto 0);

    ---------------------------------------------------------------------------
    -- Register file signals
    ---------------------------------------------------------------------------
    signal rf_rd_wave_a : std_logic_vector(3 downto 0) := (others => '0');
    signal rf_rd_idx_a  : std_logic_vector(5 downto 0) := (others => '0');
    signal rf_rd_data_a : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal rf_rd_wave_b : std_logic_vector(3 downto 0) := (others => '0');
    signal rf_rd_idx_b  : std_logic_vector(5 downto 0) := (others => '0');
    signal rf_rd_data_b : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal rf_wr_valid  : std_logic := '0';
    signal rf_wr_wave   : std_logic_vector(3 downto 0) := (others => '0');
    signal rf_wr_idx    : std_logic_vector(5 downto 0) := (others => '0');
    signal rf_wr_data   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal rf_wr_mask   : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Predicate signals
    ---------------------------------------------------------------------------
    signal pred_wr_valid    : std_logic := '0';
    signal pred_wr_wave     : std_logic_vector(3 downto 0) := (others => '0');
    signal pred_wr_idx      : std_logic_vector(1 downto 0) := (others => '0');
    signal pred_wr_data     : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal pred_wr_exec     : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal palu_valid       : std_logic := '0';
    signal palu_wave        : std_logic_vector(3 downto 0) := (others => '0');
    signal palu_op          : std_logic_vector(7 downto 0) := (others => '0');
    signal palu_pd          : std_logic_vector(1 downto 0) := (others => '0');
    signal palu_pa          : std_logic_vector(1 downto 0) := (others => '0');
    signal palu_pb          : std_logic_vector(1 downto 0) := (others => '0');
    signal pbra_valid       : std_logic := '0';
    signal pbra_wave        : std_logic_vector(3 downto 0) := (others => '0');
    signal pbra_pred        : std_logic_vector(1 downto 0) := (others => '0');
    signal pbra_exec        : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal pbra_taken       : std_logic_vector(NUM_LANES-1 downto 0);
    signal pbra_fall        : std_logic_vector(NUM_LANES-1 downto 0);
    signal pbra_all_taken   : std_logic;
    signal pbra_all_fall    : std_logic;

    ---------------------------------------------------------------------------
    -- SREG signals
    ---------------------------------------------------------------------------
    signal sreg_data : std_logic_vector(NUM_LANES*32-1 downto 0);

    ---------------------------------------------------------------------------
    -- LSU signals
    ---------------------------------------------------------------------------
    signal lsu_req_valid  : std_logic := '0';
    signal lsu_req_op     : std_logic_vector(7 downto 0) := (others => '0');
    signal lsu_req_rd_idx : std_logic_vector(5 downto 0) := (others => '0');
    signal lsu_req_base   : std_logic_vector(63 downto 0) := (others => '0');
    signal lsu_req_size   : std_logic_vector(63 downto 0) := (others => '0');
    signal lsu_req_offsets: std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lsu_req_wdata  : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lsu_req_exec   : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal lsu_req_ready  : std_logic;
    signal lsu_resp_valid : std_logic;
    signal lsu_resp_data  : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal lsu_resp_rd_idx: std_logic_vector(5 downto 0);
    signal lsu_resp_fault : std_logic;

    -- LSU DMA channels (muxed with ifetch)
    signal lsu_rd_req     : dma_rd_req_t;
    signal lsu_rd_resp    : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal lsu_wr_req     : dma_wr_req_t;
    signal lsu_wr_data_o  : dma_wr_data_t;
    signal lsu_wr_resp    : dma_wr_resp_t := DMA_WR_RESP_INIT;
    signal lsu_sb_set_valid : std_logic;
    signal lsu_sb_set_mask  : std_logic_vector(63 downto 0);
    signal lsu_sb_clr_valid : std_logic;
    signal lsu_sb_clr_mask  : std_logic_vector(63 downto 0);
    signal lsu_dbg_state    : std_logic_vector(3 downto 0);

    ---------------------------------------------------------------------------
    -- Shared memory signals
    ---------------------------------------------------------------------------
    signal smem_req_valid : std_logic := '0';
    signal smem_req_wen   : std_logic := '0';
    signal smem_req_addrs : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal smem_req_wdata : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal smem_req_exec  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal smem_req_ready : std_logic;
    signal smem_resp_valid: std_logic;
    signal smem_resp_rdata: std_logic_vector(NUM_LANES*32-1 downto 0);

    ---------------------------------------------------------------------------
    -- Barrier signals
    ---------------------------------------------------------------------------
    signal bar_valid     : std_logic := '0';
    signal bar_wg_id     : std_logic_vector(7 downto 0) := (others => '0');
    signal bar_num_waves : std_logic_vector(3 downto 0) := (others => '0');
    signal bar_release_valid : std_logic;
    signal bar_release_wg_id : std_logic_vector(7 downto 0);
    signal bar_init_valid : std_logic := '0';
    signal bar_init_id    : std_logic_vector(7 downto 0) := (others => '0');
    signal bar_free_valid : std_logic := '0';
    signal bar_free_id    : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- DMA mux: ifetch vs LSU vs Atomics read channel
    -- "00" = ifetch, "01" = LSU, "10" = atomics
    ---------------------------------------------------------------------------
    signal dma_rd_owner : std_logic_vector(1 downto 0) := "00";
    signal dma_wr_owner : std_logic := '0';  -- '0'=LSU, '1'=atomics

    ---------------------------------------------------------------------------
    -- Atomics signals
    ---------------------------------------------------------------------------
    signal atom_req_valid  : std_logic := '0';
    signal atom_req_op     : std_logic_vector(7 downto 0) := (others => '0');
    signal atom_req_addrs  : std_logic_vector(NUM_LANES*64-1 downto 0) := (others => '0');
    signal atom_req_data   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal atom_req_cmp    : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal atom_req_exec   : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal atom_req_ready  : std_logic;
    signal atom_resp_valid : std_logic;
    signal atom_resp_data  : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal atom_rd_req     : dma_rd_req_t;
    signal atom_rd_resp    : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal atom_wr_req     : dma_wr_req_t;
    signal atom_wr_data    : dma_wr_data_t;
    signal atom_wr_resp    : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Float multi-cycle signals (all float ops go through this interface)
    signal float_start  : std_logic := '0';
    signal float_done   : std_logic;
    signal float_result : std_logic_vector(NUM_LANES*32-1 downto 0);
    signal float_cmp    : std_logic_vector(NUM_LANES-1 downto 0);

    -- ifetch DMA signals (decomposed — GHDL synthesis workaround)
    signal ir_valid : std_logic := '0';
    signal ir_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal ir_len   : std_logic_vector(8 downto 0)  := (others => '0');

    -- Latched store flag (persists across ST_LSU_WAIT / ST_SMEM_WAIT)
    signal lat_is_store : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Output registers
    ---------------------------------------------------------------------------
    signal wg_ready_r    : std_logic := '0';
    signal done_valid_r  : std_logic := '0';
    signal fault_valid_r : std_logic := '0';
    signal fault_reason_r: std_logic_vector(31 downto 0) := (others => '0');
    signal busy_r        : std_logic := '0';

    -- Workgroup ID for barrier tracking
    signal cur_wg_id     : std_logic_vector(7 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- Output assignments
    ---------------------------------------------------------------------------
    wg_ready     <= wg_ready_r;
    done_valid   <= done_valid_r;
    done_wg_id_x <= lw_wg_id_x;
    done_wg_id_y <= lw_wg_id_y;
    done_wg_id_z <= lw_wg_id_z;
    fault_valid  <= fault_valid_r;
    fault_reason <= fault_reason_r;
    busy         <= busy_r;

    ---------------------------------------------------------------------------
    -- Concurrent record aggregation (GHDL synthesis workaround)
    ---------------------------------------------------------------------------
    -- ifetch DMA request from individual signals
    dma_rd_req   <= (valid => ir_valid, addr => ir_addr, len => ir_len)
                        when dma_rd_owner = "00"
                    else lsu_rd_req when dma_rd_owner = "01"
                    else atom_rd_req;
    lsu_rd_resp  <= dma_rd_resp when dma_rd_owner = "01" else DMA_RD_RESP_INIT;
    atom_rd_resp <= dma_rd_resp when dma_rd_owner = "10" else DMA_RD_RESP_INIT;

    ---------------------------------------------------------------------------
    -- DMA write mux: LSU or atomics (2-way)
    ---------------------------------------------------------------------------
    dma_wr_req   <= lsu_wr_req    when dma_wr_owner = '0' else atom_wr_req;
    dma_wr_data  <= lsu_wr_data_o when dma_wr_owner = '0' else atom_wr_data;
    lsu_wr_resp  <= dma_wr_resp   when dma_wr_owner = '0' else DMA_WR_RESP_INIT;
    atom_wr_resp <= dma_wr_resp   when dma_wr_owner = '1' else DMA_WR_RESP_INIT;

    ---------------------------------------------------------------------------
    -- Decoder instance
    ---------------------------------------------------------------------------
    u_decode : entity work.sm_decode
        port map (
            inst       => dec_inst,
            inst_valid => dec_inst_valid,
            dec_valid  => dec_valid,
            opc_class  => dec_opc_class,
            alu_op     => dec_alu_op,
            rd_idx     => dec_rd_idx,
            ra_idx     => dec_ra_idx,
            rb_idx     => dec_rb_idx,
            subop      => dec_subop,
            imm12      => dec_imm12,
            imm18      => dec_imm18,
            is_imm     => dec_is_imm,
            mem_op     => dec_mem_op,
            is_store   => dec_is_store,
            branch_op  => dec_branch_op,
            pred_op    => dec_pred_op,
            sreg_op    => dec_sreg_op,
            shared_op  => dec_shared_op,
            atomic_op  => dec_atomic_op,
            barrier_op => dec_barrier_op,
            fence_op   => dec_fence_op,
            is_ret     => dec_is_ret,
            illegal    => dec_illegal
        );

    ---------------------------------------------------------------------------
    -- ALU instance
    ---------------------------------------------------------------------------
    u_alu : entity work.sm_alu
        generic map (
            NUM_LANES      => NUM_LANES,
            G_ENABLE_FLOAT => G_ENABLE_FLOAT
        )
        port map (
            clk          => clk,
            rst          => rst,
            alu_op       => dec_alu_op,
            subop        => dec_subop,
            is_imm       => dec_is_imm,
            imm12        => dec_imm12,
            a_data       => rf_rd_data_a,
            b_data       => rf_rd_data_b,
            exec_mask    => cur_exec,
            result       => alu_result,
            cmp_result   => alu_cmp_result,
            float_start  => float_start,
            float_done   => float_done,
            float_result => float_result,
            float_cmp    => float_cmp
        );

    ---------------------------------------------------------------------------
    -- Register file instance
    ---------------------------------------------------------------------------
    u_regfile : entity work.sm_regfile
        generic map (
            NUM_LANES => NUM_LANES,
            NUM_REGS  => NUM_REGS,
            NUM_WAVES => NUM_WAVES
        )
        port map (
            clk       => clk,
            rst       => rst,
            rd_wave_a => rf_rd_wave_a,
            rd_idx_a  => rf_rd_idx_a,
            rd_data_a => rf_rd_data_a,
            rd_wave_b => rf_rd_wave_b,
            rd_idx_b  => rf_rd_idx_b,
            rd_data_b => rf_rd_data_b,
            wr_valid  => rf_wr_valid,
            wr_wave   => rf_wr_wave,
            wr_idx    => rf_wr_idx,
            wr_data   => rf_wr_data,
            wr_mask   => rf_wr_mask
        );

    ---------------------------------------------------------------------------
    -- Predicate/SREG instance
    ---------------------------------------------------------------------------
    u_pred : entity work.sm_predicate
        generic map (
            NUM_LANES => NUM_LANES,
            NUM_WAVES => NUM_WAVES,
            NUM_PREDS => GPU_PRED_REGS
        )
        port map (
            clk             => clk,
            rst             => rst,
            rd_wave         => (others => '0'),
            rd_pred_idx     => (others => '0'),
            rd_pred         => open,
            wr_valid        => pred_wr_valid,
            wr_wave         => pred_wr_wave,
            wr_pred_idx     => pred_wr_idx,
            wr_data         => pred_wr_data,
            wr_exec         => pred_wr_exec,
            palu_valid      => palu_valid,
            palu_wave       => palu_wave,
            palu_op         => palu_op,
            palu_pd         => palu_pd,
            palu_pa         => palu_pa,
            palu_pb         => palu_pb,
            pbra_valid      => pbra_valid,
            pbra_wave       => pbra_wave,
            pbra_pred       => pbra_pred,
            pbra_exec       => pbra_exec,
            pbra_taken      => pbra_taken,
            pbra_fall       => pbra_fall,
            pbra_all_taken  => pbra_all_taken,
            pbra_all_fall   => pbra_all_fall,
            sreg_valid      => dec_sreg_op,
            sreg_idx        => dec_ra_idx,
            sreg_wg_id_x    => lw_wg_id_x,
            sreg_wg_id_y    => lw_wg_id_y,
            sreg_wg_id_z    => lw_wg_id_z,
            sreg_group_x    => lw_group_x,
            sreg_group_y    => lw_group_y,
            sreg_group_z    => lw_group_z,
            sreg_desc_root  => lw_desc_root,
            sreg_param_lo   => lw_param_addr(31 downto 0),
            sreg_param_hi   => lw_param_addr(63 downto 32),
            sreg_data       => sreg_data
        );

    ---------------------------------------------------------------------------
    -- LSU instance
    ---------------------------------------------------------------------------
    u_lsu : entity work.sm_lsu
        generic map (NUM_LANES => NUM_LANES)
        port map (
            clk          => clk,
            rst          => rst,
            req_valid    => lsu_req_valid,
            req_op       => lsu_req_op,
            req_rd_idx   => lsu_req_rd_idx,
            req_base     => lsu_req_base,
            req_size     => lsu_req_size,
            req_offsets  => lsu_req_offsets,
            req_wdata    => lsu_req_wdata,
            req_exec     => lsu_req_exec,
            req_ready    => lsu_req_ready,
            resp_valid   => lsu_resp_valid,
            resp_data    => lsu_resp_data,
            resp_rd_idx  => lsu_resp_rd_idx,
            resp_fault   => lsu_resp_fault,
            dma_rd_req   => lsu_rd_req,
            dma_rd_resp  => lsu_rd_resp,
            dma_wr_req   => lsu_wr_req,
            dma_wr_data  => lsu_wr_data_o,
            dma_wr_resp  => lsu_wr_resp,
            sb_set_valid => lsu_sb_set_valid,
            sb_set_mask  => lsu_sb_set_mask,
            sb_clr_valid => lsu_sb_clr_valid,
            sb_clr_mask  => lsu_sb_clr_mask,
            dbg_lsu_state => lsu_dbg_state
        );

    ---------------------------------------------------------------------------
    -- Shared memory instance
    ---------------------------------------------------------------------------
    u_smem : entity work.sm_sharedmem
        generic map (
            NUM_LANES => NUM_LANES,
            MEM_SIZE  => G_SHARED_MEM
        )
        port map (
            clk       => clk,
            rst       => rst,
            req_valid => smem_req_valid,
            req_wen   => smem_req_wen,
            req_addrs => smem_req_addrs,
            req_wdata => smem_req_wdata,
            req_exec  => smem_req_exec,
            req_ready => smem_req_ready,
            resp_valid=> smem_resp_valid,
            resp_rdata=> smem_resp_rdata
        );

    ---------------------------------------------------------------------------
    -- Barrier instance
    ---------------------------------------------------------------------------
    u_barrier : entity work.sm_barrier
        generic map (MAX_WG => 16)
        port map (
            clk           => clk,
            rst           => rst,
            bar_valid     => bar_valid,
            bar_wg_id     => bar_wg_id,
            bar_num_waves => bar_num_waves,
            release_valid => bar_release_valid,
            release_wg_id => bar_release_wg_id,
            wg_init_valid => bar_init_valid,
            wg_init_id    => bar_init_id,
            wg_free_valid => bar_free_valid,
            wg_free_id    => bar_free_id
        );

    ---------------------------------------------------------------------------
    -- Atomics instance
    ---------------------------------------------------------------------------
    u_atomics : entity work.sm_atomics
        generic map (NUM_LANES => NUM_LANES)
        port map (
            clk         => clk,
            rst         => rst,
            req_valid   => atom_req_valid,
            req_op      => atom_req_op,
            req_addrs   => atom_req_addrs,
            req_data    => atom_req_data,
            req_cmp     => atom_req_cmp,
            req_exec    => atom_req_exec,
            req_ready   => atom_req_ready,
            resp_valid  => atom_resp_valid,
            resp_data   => atom_resp_data,
            dma_rd_req  => atom_rd_req,
            dma_rd_resp => atom_rd_resp,
            dma_wr_req  => atom_wr_req,
            dma_wr_data => atom_wr_data,
            dma_wr_resp => atom_wr_resp
        );

    ---------------------------------------------------------------------------
    -- Main pipeline FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable fetch_addr    : unsigned(63 downto 0);
        variable wave_idx      : natural range 0 to NUM_WAVES-1;
        variable branch_target : unsigned(31 downto 0);
        variable imm18_sext    : signed(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          <= ST_IDLE;
                wg_ready_r     <= '0';
                done_valid_r   <= '0';
                fault_valid_r  <= '0';
                fault_reason_r <= (others => '0');
                busy_r         <= '0';
                ir_valid       <= '0';
                ir_addr        <= (others => '0');
                ir_len         <= (others => '0');
                rf_wr_valid    <= '0';
                dec_inst_valid <= '0';
                lw_wg_id_x     <= (others => '0');
                lw_wg_id_y     <= (others => '0');
                lw_wg_id_z     <= (others => '0');
                lw_kernel_addr <= (others => '0');
                lw_param_addr  <= (others => '0');
                lw_desc_root   <= (others => '0');
                lw_group_x     <= (others => '0');
                lw_group_y     <= (others => '0');
                lw_group_z     <= (others => '0');
                lw_max_regs    <= (others => '0');
                lw_shared_bytes<= (others => '0');
                lw_entry_pc    <= (others => '0');
                lw_num_waves   <= (others => '0');
                lw_shader_type <= (others => '0');
                waves_active   <= (others => '0');
                cur_wave       <= (others => '0');
                wave_init_cnt  <= (others => '0');
                cur_pc         <= (others => '0');
                cur_inst       <= (others => '0');
                cur_exec       <= (others => '1');
                wave_valid_mask <= (others => '0');
                dma_rd_owner   <= "00";
                dma_wr_owner   <= '0';
                atom_req_valid <= '0';
                lsu_req_valid  <= '0';
                lat_is_store   <= '0';
                smem_req_valid <= '0';
                float_start    <= '0';
                bar_valid      <= '0';
                bar_init_valid <= '0';
                bar_free_valid <= '0';
                pred_wr_valid  <= '0';
                palu_valid     <= '0';
                pbra_valid     <= '0';
                cur_wg_id      <= (others => '0');
            else
                -- Default: clear pulses
                done_valid_r   <= '0';
                fault_valid_r  <= '0';
                rf_wr_valid    <= '0';
                pred_wr_valid  <= '0';
                palu_valid     <= '0';
                pbra_valid     <= '0';
                bar_valid      <= '0';
                bar_init_valid <= '0';
                bar_free_valid <= '0';
                float_start    <= '0';

                case state is

                    -------------------------------------------------------
                    -- ST_IDLE: Accept workgroup
                    -------------------------------------------------------
                    when ST_IDLE =>
                        wg_ready_r     <= '1';
                        busy_r         <= '0';
                        ir_valid       <= '0';
                        dec_inst_valid <= '0';
                        dma_rd_owner   <= "00";
                        lsu_req_valid  <= '0';
                        smem_req_valid <= '0';

                        if wg_valid = '1' and wg_ready_r = '1' then
                            wg_ready_r     <= '0';
                            lw_wg_id_x     <= wg_desc.wg_id_x;
                            lw_wg_id_y     <= wg_desc.wg_id_y;
                            lw_wg_id_z     <= wg_desc.wg_id_z;
                            lw_kernel_addr <= wg_desc.kernel_addr;
                            lw_param_addr  <= wg_desc.param_addr;
                            lw_desc_root   <= wg_desc.desc_root;
                            lw_group_x     <= wg_desc.group_x;
                            lw_group_y     <= wg_desc.group_y;
                            lw_group_z     <= wg_desc.group_z;
                            lw_max_regs    <= wg_desc.max_regs;
                            lw_shared_bytes<= wg_desc.shared_bytes;
                            lw_entry_pc    <= wg_desc.entry_pc;
                            lw_num_waves   <= wg_desc.num_waves;
                            lw_shader_type <= wg_desc.shader_type;
                            busy_r         <= '1';

                            waves_active  <= resize(unsigned(wg_desc.num_waves), 5);
                            wave_init_cnt <= (others => '0');
                            cur_wave      <= (others => '0');
                            cur_wg_id     <= wg_desc.wg_id_x(7 downto 0);

                            bar_init_valid <= '1';
                            bar_init_id    <= wg_desc.wg_id_x(7 downto 0);

                            state <= ST_INIT_WAVES;
                        end if;

                    -------------------------------------------------------
                    -- ST_INIT_WAVES: Set up initial wave PCs and exec masks
                    -------------------------------------------------------
                    when ST_INIT_WAVES =>
                        wave_idx := safe_to_nat(wave_init_cnt);

                        wave_pcs(wave_idx) <= unsigned(lw_kernel_addr(31 downto 0))
                                            + unsigned(lw_entry_pc);

                        wave_valid_mask(wave_idx) <= '1';
                        for lane in 0 to NUM_LANES-1 loop
                            wave_exec_masks(wave_idx*NUM_LANES + lane) <= '1';
                        end loop;

                        if wave_init_cnt + 1 >= unsigned(lw_num_waves) then
                            cur_wave <= (others => '0');
                            cur_pc   <= unsigned(lw_kernel_addr(31 downto 0))
                                      + unsigned(lw_entry_pc);
                            cur_exec <= (others => '1');
                            dma_rd_owner <= "00";
                            state <= ST_FETCH_REQ;
                        else
                            wave_init_cnt <= wave_init_cnt + 1;
                        end if;

                    -------------------------------------------------------
                    -- ST_FETCH_REQ: Issue DMA read for instruction
                    -------------------------------------------------------
                    when ST_FETCH_REQ =>
                        dma_rd_owner <= "00";
                        fetch_addr := resize(cur_pc, 64);
                        ir_valid <= '1';
                        ir_addr  <= std_logic_vector(fetch_addr(63 downto 4))
                                   & "0000";
                        ir_len   <= std_logic_vector(to_unsigned(1, 9));

                        if ir_valid = '1' and dma_rd_resp.ready = '1' then
                            ir_valid <= '0';
                            state <= ST_FETCH_DATA;
                        end if;

                    -------------------------------------------------------
                    -- ST_FETCH_DATA: Receive instruction data
                    -------------------------------------------------------
                    when ST_FETCH_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            case cur_pc(3 downto 2) is
                                when "00"   => cur_inst <= dma_rd_resp.data( 31 downto   0);
                                when "01"   => cur_inst <= dma_rd_resp.data( 63 downto  32);
                                when "10"   => cur_inst <= dma_rd_resp.data( 95 downto  64);
                                when "11"   => cur_inst <= dma_rd_resp.data(127 downto  96);
                                when others => cur_inst <= dma_rd_resp.data( 31 downto   0);
                            end case;
                            state <= ST_DECODE;
                        end if;

                    -------------------------------------------------------
                    -- ST_DECODE: Present instruction to decoder, issue reg reads
                    -------------------------------------------------------
                    when ST_DECODE =>
                        dec_inst       <= cur_inst;
                        dec_inst_valid <= '1';

                        rf_rd_wave_a <= std_logic_vector(cur_wave);
                        rf_rd_idx_a  <= cur_inst(19 downto 14);  -- rA
                        rf_rd_wave_b <= std_logic_vector(cur_wave);
                        -- For store ops (IMM12 format): rB field overlaps
                        -- imm12, so read rd (store data source) on port B instead
                        if cur_inst(7 downto 0) = ISA_STW or
                           cur_inst(7 downto 0) = ISA_STB or
                           cur_inst(7 downto 0) = ISA_STH or
                           cur_inst(7 downto 0) = ISA_STSW then
                            rf_rd_idx_b <= cur_inst(13 downto 8);   -- rd
                        else
                            rf_rd_idx_b <= cur_inst(25 downto 20);  -- rB
                        end if;

                        state <= ST_REG_READ;

                    -------------------------------------------------------
                    -- ST_REG_READ: Wait one cycle for reg file read
                    -------------------------------------------------------
                    when ST_REG_READ =>
                        state <= ST_EXECUTE;

                    -------------------------------------------------------
                    -- ST_EXECUTE: Execute the decoded instruction
                    -------------------------------------------------------
                    when ST_EXECUTE =>
                        dec_inst_valid <= '0';

                        if dec_is_ret = '1' then
                            wave_idx := safe_to_nat(cur_wave);
                            wave_valid_mask(wave_idx) <= '0';
                            waves_active <= waves_active - 1;
                            state <= ST_RETIRE;

                        elsif dec_sreg_op = '1' then
                            rf_wr_valid <= '1';
                            rf_wr_wave  <= std_logic_vector(cur_wave);
                            rf_wr_idx   <= dec_rd_idx;
                            rf_wr_data  <= sreg_data;
                            rf_wr_mask  <= cur_exec;
                            state <= ST_WRITEBACK;

                        elsif dec_alu_op = ISA_CMP then
                            -- CMP: write compare result to predicate register
                            pred_wr_valid <= '1';
                            pred_wr_wave  <= std_logic_vector(cur_wave);
                            pred_wr_idx   <= dec_rd_idx(1 downto 0);
                            pred_wr_data  <= alu_cmp_result;
                            pred_wr_exec  <= cur_exec;
                            state <= ST_WRITEBACK;

                        elsif dec_pred_op = '1' then
                            -- PAND/POR/PXOR/PNOT/PMOV
                            palu_valid <= '1';
                            palu_wave  <= std_logic_vector(cur_wave);
                            palu_op    <= dec_alu_op;
                            palu_pd    <= dec_rd_idx(1 downto 0);
                            palu_pa    <= dec_ra_idx(1 downto 0);
                            palu_pb    <= dec_rb_idx(1 downto 0);
                            state <= ST_WRITEBACK;

                        elsif dec_branch_op = '1' then
                            state <= ST_BRANCH;

                        elsif dec_mem_op = '1' then
                            dma_rd_owner  <= "01";
                            lat_is_store  <= dec_is_store;
                            lsu_req_valid <= '1';
                            lsu_req_op    <= dec_alu_op;
                            lsu_req_rd_idx<= dec_rd_idx;
                            lsu_req_base  <= (others => '0');
                            lsu_req_size  <= (others => '1');  -- no descriptor bounds yet
                            for lane in 0 to NUM_LANES-1 loop
                                lsu_req_offsets(lane*32+31 downto lane*32) <=
                                    std_logic_vector(
                                        unsigned(rf_rd_data_a(lane*32+31 downto lane*32))
                                        + unsigned(std_logic_vector'(
                                            (31 downto 12 => dec_imm12(11)) & dec_imm12))
                                    );
                            end loop;
                            lsu_req_wdata <= rf_rd_data_b;  -- rd value (store data)
                            lsu_req_exec  <= cur_exec;
                            state <= ST_LSU_WAIT;

                        elsif dec_shared_op = '1' and dec_barrier_op = '1' then
                            bar_valid     <= '1';
                            bar_wg_id     <= cur_wg_id;
                            bar_num_waves <= lw_num_waves;
                            state <= ST_WRITEBACK;

                        elsif dec_shared_op = '1' and dec_fence_op = '1' then
                            -- FENCE_WG / FENCE_DEV: no-op in in-order pipeline
                            state <= ST_WRITEBACK;

                        elsif dec_shared_op = '1' then
                            -- LDSW / STSW
                            lat_is_store   <= dec_is_store;
                            smem_req_valid <= '1';
                            smem_req_wen   <= dec_is_store;
                            smem_req_addrs <= rf_rd_data_a;
                            smem_req_wdata <= rf_rd_data_b;
                            smem_req_exec  <= cur_exec;
                            state <= ST_SMEM_WAIT;

                        elsif dec_atomic_op = '1' then
                            atom_req_op   <= dec_alu_op;
                            atom_req_exec <= cur_exec;
                            for lane in 0 to NUM_LANES-1 loop
                                atom_req_addrs(lane*64+31 downto lane*64)
                                    <= rf_rd_data_a(lane*32+31 downto lane*32);
                                atom_req_addrs(lane*64+63 downto lane*64+32)
                                    <= (others => '0');
                            end loop;
                            if dec_alu_op = ISA_ATOM_CAS then
                                atom_req_cmp <= rf_rd_data_b;
                                rf_rd_wave_a <= std_logic_vector(cur_wave);
                                rf_rd_idx_a  <= dec_rd_idx;
                                state <= ST_ATOM_READ_RD;
                            else
                                atom_req_data  <= rf_rd_data_b;
                                atom_req_cmp   <= (others => '0');
                                atom_req_valid <= '1';
                                dma_rd_owner   <= "10";
                                dma_wr_owner   <= '1';
                                state <= ST_ATOM_WAIT;
                            end if;

                        elsif dec_opc_class = x"9" then
                            -- CLASS_FLOAT: all float ops are multi-cycle
                            float_start <= '1';
                            state <= ST_FLOAT_WAIT;

                        elsif dec_opc_class = x"B" then
                            -- CLASS_QUAD_SHFL: single-cycle lane permutation
                            rf_wr_valid <= '1';
                            rf_wr_wave  <= std_logic_vector(cur_wave);
                            rf_wr_idx   <= dec_rd_idx;
                            rf_wr_data  <= alu_result;
                            rf_wr_mask  <= cur_exec;
                            state <= ST_WRITEBACK;

                        elsif dec_illegal = '0' then
                            rf_wr_valid <= '1';
                            rf_wr_wave  <= std_logic_vector(cur_wave);
                            rf_wr_idx   <= dec_rd_idx;
                            rf_wr_data  <= alu_result;
                            rf_wr_mask  <= cur_exec;
                            state <= ST_WRITEBACK;

                        else
                            fault_valid_r  <= '1';
                            fault_reason_r <= FAULT_ILLEGAL_PACKET;
                            state <= ST_FAULT;
                        end if;

                    -------------------------------------------------------
                    -- ST_BRANCH: Handle BRA and PBRA
                    -------------------------------------------------------
                    when ST_BRANCH =>
                        -- Branch target: PC + sign-extended(imm18) * 4
                        imm18_sext := resize(signed(dec_imm18), 32);
                        branch_target := unsigned(
                            signed(cur_pc) + shift_left(imm18_sext, 2));

                        if dec_alu_op = ISA_PBRA then
                            -- Set up PBRA evaluation (registered inputs
                            -- to sm_predicate combinational logic)
                            pbra_valid <= '1';
                            pbra_wave  <= std_logic_vector(cur_wave);
                            pbra_pred  <= dec_rd_idx(1 downto 0);
                            pbra_exec  <= cur_exec;
                            -- Wait one cycle for combinational outputs
                            state <= ST_BRANCH_EVAL;
                        else
                            -- BRA: unconditional branch
                            wave_idx := safe_to_nat(cur_wave);
                            wave_pcs(wave_idx) <= branch_target;
                            cur_pc <= branch_target;
                            state <= ST_FETCH_REQ;
                        end if;

                    when ST_BRANCH_EVAL =>
                        -- PBRA: read combinational results from sm_predicate
                        -- (pbra_valid/wave/pred/exec are now registered and stable)
                        imm18_sext := resize(signed(dec_imm18), 32);
                        branch_target := unsigned(
                            signed(cur_pc) + shift_left(imm18_sext, 2));

                        pbra_valid <= '0';
                        wave_idx := safe_to_nat(cur_wave);

                        if pbra_all_fall = '1' then
                            -- No lanes taken: fall through
                            wave_pcs(wave_idx) <= cur_pc + 4;
                            cur_pc <= cur_pc + 4;
                        else
                            -- Some or all lanes taken: branch
                            wave_pcs(wave_idx) <= branch_target;
                            cur_pc <= branch_target;
                            if pbra_all_taken = '0' then
                                -- Divergence: narrow exec mask to taken lanes
                                cur_exec <= pbra_taken;
                                for lane in 0 to NUM_LANES-1 loop
                                    wave_exec_masks(wave_idx*NUM_LANES + lane)
                                        <= pbra_taken(lane);
                                end loop;
                            end if;
                        end if;

                        state <= ST_FETCH_REQ;

                    -------------------------------------------------------
                    -- ST_LSU_WAIT: Wait for LSU to complete
                    -------------------------------------------------------
                    when ST_LSU_WAIT =>
                        lsu_req_valid <= '0';

                        if lsu_resp_valid = '1' then
                            dma_rd_owner <= "00";

                            if lsu_resp_fault = '1' then
                                fault_valid_r  <= '1';
                                fault_reason_r <= FAULT_PERM_VIOLATION;
                                state <= ST_FAULT;
                            else
                                if lat_is_store = '0' then
                                    rf_wr_valid <= '1';
                                    rf_wr_wave  <= std_logic_vector(cur_wave);
                                    rf_wr_idx   <= lsu_resp_rd_idx;
                                    rf_wr_data  <= lsu_resp_data;
                                    rf_wr_mask  <= cur_exec;
                                end if;
                                state <= ST_WRITEBACK;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- ST_SMEM_WAIT: Wait for shared memory to complete
                    -------------------------------------------------------
                    when ST_SMEM_WAIT =>
                        smem_req_valid <= '0';

                        if smem_resp_valid = '1' then
                            if lat_is_store = '0' then
                                rf_wr_valid <= '1';
                                rf_wr_wave  <= std_logic_vector(cur_wave);
                                rf_wr_idx   <= dec_rd_idx;
                                rf_wr_data  <= smem_resp_rdata;
                                rf_wr_mask  <= cur_exec;
                            end if;
                            state <= ST_WRITEBACK;
                        end if;

                    -------------------------------------------------------
                    -- ST_ATOM_READ_RD: Extra reg read for CAS (rD)
                    -------------------------------------------------------
                    when ST_ATOM_READ_RD =>
                        atom_req_data  <= rf_rd_data_a;
                        atom_req_valid <= '1';
                        dma_rd_owner   <= "10";
                        dma_wr_owner   <= '1';
                        state <= ST_ATOM_WAIT;

                    -------------------------------------------------------
                    -- ST_ATOM_WAIT: Wait for atomics to complete
                    -------------------------------------------------------
                    when ST_ATOM_WAIT =>
                        atom_req_valid <= '0';
                        if atom_resp_valid = '1' then
                            dma_rd_owner <= "00";
                            dma_wr_owner <= '0';
                            rf_wr_valid  <= '1';
                            rf_wr_wave   <= std_logic_vector(cur_wave);
                            rf_wr_idx    <= dec_rd_idx;
                            rf_wr_data   <= atom_resp_data;
                            rf_wr_mask   <= cur_exec;
                            state <= ST_WRITEBACK;
                        end if;

                    -------------------------------------------------------
                    -- ST_FLOAT_WAIT: Wait for float multi-cycle completion
                    -------------------------------------------------------
                    when ST_FLOAT_WAIT =>
                        if float_done = '1' then
                            if dec_alu_op = ISA_FCMP then
                                -- FCMP: write compare result to predicate register
                                pred_wr_valid <= '1';
                                pred_wr_wave  <= std_logic_vector(cur_wave);
                                pred_wr_idx   <= dec_rd_idx(1 downto 0);
                                pred_wr_data  <= float_cmp;
                                pred_wr_exec  <= cur_exec;
                            else
                                -- All other float ops: write to GPR
                                rf_wr_valid <= '1';
                                rf_wr_wave  <= std_logic_vector(cur_wave);
                                rf_wr_idx   <= dec_rd_idx;
                                rf_wr_data  <= float_result;
                                rf_wr_mask  <= cur_exec;
                            end if;
                            state <= ST_WRITEBACK;
                        end if;

                    -------------------------------------------------------
                    -- ST_WRITEBACK: Advance PC
                    -------------------------------------------------------
                    when ST_WRITEBACK =>
                        rf_wr_valid <= '0';
                        wave_idx := safe_to_nat(cur_wave);
                        wave_pcs(wave_idx) <= cur_pc + 4;
                        cur_pc <= cur_pc + 4;
                        state <= ST_FETCH_REQ;

                    -------------------------------------------------------
                    -- ST_RETIRE: Wave completed, check if more waves
                    -------------------------------------------------------
                    when ST_RETIRE =>
                        if waves_active = 0 then
                            bar_free_valid <= '1';
                            bar_free_id    <= cur_wg_id;
                            state <= ST_DONE;
                        else
                            for i in 0 to NUM_WAVES-1 loop
                                if wave_valid_mask(i) = '1' then
                                    cur_wave <= to_unsigned(i, 4);
                                    cur_pc   <= wave_pcs(i);
                                    cur_exec <= wave_exec_masks(
                                        i*NUM_LANES+NUM_LANES-1 downto i*NUM_LANES);
                                    exit;
                                end if;
                            end loop;
                            state <= ST_FETCH_REQ;
                        end if;

                    -------------------------------------------------------
                    -- ST_DONE: Signal workgroup completion
                    -------------------------------------------------------
                    when ST_DONE =>
                        done_valid_r <= '1';
                        busy_r       <= '0';
                        state        <= ST_IDLE;

                    -------------------------------------------------------
                    -- ST_FAULT: Signal fault
                    -------------------------------------------------------
                    when ST_FAULT =>
                        busy_r <= '0';
                        state  <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

    -- Debug state encoding (concurrent)
    -- When in ST_LSU_WAIT, show LSU sub-state (1xxxx = LSU sub-states)
    -- Otherwise, show SM pipeline state (0xxxx)
    dbg_state <= '1' & lsu_dbg_state when state = ST_LSU_WAIT
            else "00000" when state = ST_IDLE
            else "00001" when state = ST_INIT_WAVES
            else "00010" when state = ST_FETCH_REQ
            else "00011" when state = ST_FETCH_DATA
            else "00100" when state = ST_DECODE
            else "00101" when state = ST_REG_READ
            else "00110" when state = ST_EXECUTE
            else "00111" when state = ST_WRITEBACK
            else "01001" when state = ST_SMEM_WAIT
            else "01010" when state = ST_ATOM_READ_RD
            else "01011" when state = ST_ATOM_WAIT
            else "01100" when state = ST_FLOAT_WAIT
            else "01101" when state = ST_BRANCH
            else "01110" when state = ST_BRANCH_EVAL
            else "01111" when state = ST_RETIRE
            else "00000"; -- ST_DONE/ST_FAULT (shouldn't be stuck)

end architecture rtl;
