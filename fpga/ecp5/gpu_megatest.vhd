-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_megatest.vhd
-- Standard: VHDL-2008
-- GPU ECP5 FPGA megatest: progressive validation of GPU full command pipeline.
-- Phase 6: Instantiates gpu_top (with G_ENABLE_GFX=false) and drives commands
-- through the full pipeline: doorbell -> queue_manager -> cmd_streamer ->
-- command routing -> compute_frontend/copy_engine -> sm_cluster -> DMA -> BRAM.
--
-- Phases:
--   1: ALU smoke (SREG, ADDI, SHLI, ADD, STW, RET)
--   2: Memory load/store (LDW, STW through LSU + DMA)
--   3: Predicate + Branch (CMP.LT, PBRA, BRA)
--   4: Shared Memory + Barrier (STSW, LDSW, BAR_WG)
--   5: Copy Engine FILL (pattern fill via copy_engine)
--
-- BRAM layout (16KB):
--   0x0000-0x001F: Kernel object header (32 bytes)
--   0x0020-0x00FF: Kernel code (up to 224 bytes)
--   0x0100-0x01FF: Output data buffer
--   0x0200-0x02FF: Input data buffer
--   0x0400-0x07FF: Command ring 0 — GFXC (1KB)
--   0x0800-0x0BFF: Command ring 1 — COPY (1KB)
--   0x1000-0x1FFF: Copy engine target region
--
-- LED protocol:
--   LED7: heartbeat (~2.8 s period at 12 MHz)
--   LED6:0: current test number during run
--   Knight rider sweep: ALL PASS
--   All-on: FAIL

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi4lite_pkg.all;
use work.axi4_pkg.all;
use work.axi_dma_pkg.all;

entity gpu_megatest is
    port (
        sys_clk  : in  std_logic;
        pll_lock : in  std_logic;
        led_o    : out std_logic_vector(7 downto 0)
    );
end entity gpu_megatest;

architecture rtl of gpu_megatest is

    ---------------------------------------------------------------------------
    -- GPU configuration (small for ECP5)
    ---------------------------------------------------------------------------
    constant G_LANES      : positive := 4;
    constant G_WAVES      : positive := 4;
    constant G_REGS       : positive := 16;
    constant G_SHARED_MEM : positive := 4096;
    constant BRAM_ADDR_BITS : natural := 14;  -- 16KB

    ---------------------------------------------------------------------------
    -- Pre-computed instruction and header constants
    ---------------------------------------------------------------------------
    type word_array_t is array (natural range <>) of
        std_logic_vector(31 downto 0);

    -- Kernel object header: magic, isa_ver=1, code_size=256, max_regs=16,
    -- shared=0, entry=0x20
    constant KOBJ_HDR : word_array_t(0 to 7) := (
        x"4B4F424A",  -- magic
        x"00000001",  -- flags(0) | isa_ver(1)
        x"00000100",  -- code_size = 256
        x"00000000",  -- const_size = 0
        x"00000010",  -- max_regs = 16
        x"00000000",  -- shared_bytes = 0
        x"00000020",  -- entry_pc = 0x20
        x"00000000"   -- reserved
    );

    ---------------------------------------------------------------------------
    -- Phase 1 kernel: ALU smoke test
    ---------------------------------------------------------------------------
    constant KERN1_CODE : word_array_t(0 to 5) := (
        x"00000160",  -- SREG r1, LANE_ID
        x"10000270",  -- ADDI r2, r0, 0x100
        x"00204374",  -- SHLI r3, r1, 2
        x"00308201",  -- ADD  r2, r2, r3
        x"00008133",  -- STW  r1, r2, 0
        x"00000022"   -- RET
    );

    ---------------------------------------------------------------------------
    -- Phase 2 kernel: Memory load/store
    ---------------------------------------------------------------------------
    constant KERN2_CODE : word_array_t(0 to 9) := (
        x"00000160",  -- SREG r1, LANE_ID
        x"20000570",  -- ADDI r5, r0, 0x200
        x"00204374",  -- SHLI r3, r1, 2
        x"00314501",  -- ADD  r5, r5, r3
        x"00014430",  -- LDW  r4, r5, 0
        x"02A10470",  -- ADDI r4, r4, 42
        x"10000670",  -- ADDI r6, r0, 0x100
        x"00318601",  -- ADD  r6, r6, r3
        x"00018433",  -- STW  r4, r6, 0
        x"00000022"   -- RET
    );

    constant KERN2_INPUT : word_array_t(0 to 3) := (
        x"0000000A", x"00000014", x"0000001E", x"00000028"
    );

    constant KERN2_EXPECT : word_array_t(0 to 3) := (
        x"00000034", x"0000003E", x"00000048", x"00000052"
    );

    ---------------------------------------------------------------------------
    -- Phase 3 kernel: Predicate + Branch
    ---------------------------------------------------------------------------
    constant KERN3_CODE : word_array_t(0 to 17) := (
        x"00000160",  -- SREG r1, LANE_ID
        x"00A00370",  -- ADDI r3, r0, 10
        x"08304010",  -- CMP.LT p0, r1, r3
        x"0000C021",  -- PBRA p0, +3
        x"0C800270",  -- ADDI r2, r0, 200
        x"00008020",  -- BRA +2
        x"06400270",  -- ADDI r2, r0, 100
        x"00000370",  -- ADDI r3, r0, 0
        x"08304010",  -- CMP.LT p0, r1, r3
        x"0000C021",  -- PBRA p0, +3
        x"03208270",  -- ADDI r2, r2, 50
        x"00008020",  -- BRA +2
        x"3E700270",  -- ADDI r2, r0, 999
        x"10000570",  -- ADDI r5, r0, 0x100
        x"00204674",  -- SHLI r6, r1, 2
        x"00614501",  -- ADD  r5, r5, r6
        x"00014233",  -- STW  r2, r5, 0
        x"00000022"   -- RET
    );

    constant KERN3_EXPECT : word_array_t(0 to 3) := (
        x"00000096", x"00000096", x"00000096", x"00000096"
    );

    ---------------------------------------------------------------------------
    -- Phase 4 kernel: Shared Memory + Barrier
    ---------------------------------------------------------------------------
    constant KERN4_CODE : word_array_t(0 to 11) := (
        x"00000160",  -- SREG r1, LANE_ID
        x"00204274",  -- SHLI r2, r1, 2
        x"00008141",  -- STSW r1, r2, 0
        x"00000042",  -- BAR_WG
        x"00104373",  -- XORI r3, r1, 1
        x"0020C474",  -- SHLI r4, r3, 2
        x"00010540",  -- LDSW r5, r4, 0
        x"10000670",  -- ADDI r6, r0, 0x100
        x"00204774",  -- SHLI r7, r1, 2
        x"00718601",  -- ADD  r6, r6, r7
        x"00018533",  -- STW  r5, r6, 0
        x"00000022"   -- RET
    );

    -- Phase 4 kernel header: shared_bytes=64
    constant KOBJ_HDR4 : word_array_t(0 to 7) := (
        x"4B4F424A",  -- magic
        x"00000001",  -- flags(0) | isa_ver(1)
        x"00000100",  -- code_size = 256
        x"00000000",  -- const_size = 0
        x"00000010",  -- max_regs = 16
        x"00000040",  -- shared_bytes = 64
        x"00000020",  -- entry_pc = 0x20
        x"00000000"   -- reserved
    );

    constant KERN4_EXPECT : word_array_t(0 to 3) := (
        x"00000001", x"00000000", x"00000003", x"00000002"
    );

    ---------------------------------------------------------------------------
    -- Phase 5: Copy Engine FILL expected output
    ---------------------------------------------------------------------------
    constant KERN5_EXPECT : word_array_t(0 to 3) := (
        x"DEADBEEF", x"DEADBEEF", x"DEADBEEF", x"DEADBEEF"
    );

    ---------------------------------------------------------------------------
    -- Command ring constants
    ---------------------------------------------------------------------------
    constant DISPATCH_DW    : natural := 9;
    constant DISPATCH_BYTES : natural := 36;
    constant FILL_DW        : natural := 5;
    constant FILL_BYTES     : natural := 20;

    -- GFXC ring base/size in BRAM
    constant GFXC_RING_BASE : unsigned(13 downto 0) := to_unsigned(16#400#, 14);
    constant COPY_RING_BASE : unsigned(13 downto 0) := to_unsigned(16#800#, 14);
    constant RING_SIZE      : std_logic_vector(31 downto 0) := x"00000400";

    -- DISPATCH command: 9 DWORDs
    -- Header: opcode=0x20(DISPATCH), engine=0x00(GFXC), len_dw=9, flags=0
    -- grid_x=4, grid_y=1, grid_z=1, group_x=4, group_y=1, group_z=1
    constant DISPATCH_CMD : word_array_t(0 to 8) := (
        x"00090020",  -- DW0: header
        x"00000000",  -- DW1: kernel_addr[31:0]
        x"00000000",  -- DW2: kernel_addr[63:32]
        x"00000000",  -- DW3: param_addr[31:0]
        x"00000000",  -- DW4: param_addr[63:32]
        x"00000000",  -- DW5: desc_root
        x"00010004",  -- DW6: {grid_y=1, grid_x=4}
        x"00040001",  -- DW7: {group_x=4, grid_z=1}
        x"00010001"   -- DW8: {group_z=1, group_y=1}
    );

    -- FILL command: 5 DWORDs
    -- Header: opcode=0x32(FILL), engine=0x02(COPY), len_dw=5, flags=0
    constant FILL_CMD : word_array_t(0 to 4) := (
        x"00050232",  -- DW0: header
        x"00001000",  -- DW1: dst_addr[31:0]
        x"00000000",  -- DW2: dst_addr[63:32]
        x"00000010",  -- DW3: remaining = 16
        x"DEADBEEF"   -- DW4: pattern32
    );

    ---------------------------------------------------------------------------
    -- FSM state
    ---------------------------------------------------------------------------
    type state_t is (
        ST_RESET_WAIT,
        ST_QM_LOAD_0,
        ST_QM_LOAD_1,
        -- BRAM preload states
        ST_LOAD_HDR,
        ST_LOAD_CODE,
        ST_LOAD_INPUT,
        ST_CLEAR_OUTPUT,
        -- Command ring + doorbell
        ST_LOAD_CMD_RING,
        ST_DOORBELL,
        ST_WAIT_GPU_DONE,
        -- Verify
        ST_VERIFY_SETUP,
        ST_VERIFY_PRIME,
        ST_VERIFY_READ,
        -- Result
        ST_NEXT_PHASE,
        ST_PASS,
        ST_FAIL
    );
    signal state : state_t := ST_RESET_WAIT;

    ---------------------------------------------------------------------------
    -- Reset synchronizer
    ---------------------------------------------------------------------------
    signal rst_sr : std_logic_vector(3 downto 0) := (others => '1');
    signal rst    : std_logic;

    ---------------------------------------------------------------------------
    -- Test tracking
    ---------------------------------------------------------------------------
    signal test_num   : unsigned(6 downto 0) := (others => '0');
    signal phase      : unsigned(3 downto 0) := x"1";
    constant NUM_PHASES : natural := 5;

    ---------------------------------------------------------------------------
    -- BRAM loading
    ---------------------------------------------------------------------------
    signal word_idx   : natural range 0 to 31 := 0;
    signal byte_sel   : natural range 0 to 3 := 0;

    ---------------------------------------------------------------------------
    -- DA port to BRAM
    ---------------------------------------------------------------------------
    signal da_addr    : std_logic_vector(BRAM_ADDR_BITS-1 downto 0) := (others => '0');
    signal da_wdata   : std_logic_vector(7 downto 0) := (others => '0');
    signal da_wen     : std_logic := '0';
    signal da_rdata   : std_logic_vector(7 downto 0);

    ---------------------------------------------------------------------------
    -- Verification
    ---------------------------------------------------------------------------
    signal verify_idx  : natural range 0 to 15 := 0;
    signal verify_byte : natural range 0 to 3 := 0;
    signal expect_word : std_logic_vector(31 downto 0) := (others => '0');
    signal verify_base : unsigned(BRAM_ADDR_BITS-1 downto 0) :=
        to_unsigned(16#100#, BRAM_ADDR_BITS);

    ---------------------------------------------------------------------------
    -- Heartbeat, watchdog, knight rider
    ---------------------------------------------------------------------------
    signal hb_cnt   : unsigned(24 downto 0) := (others => '0');
    signal kr_cnt   : unsigned(23 downto 0) := (others => '0');
    signal kr_reg   : std_logic_vector(6 downto 0) := "0000001";
    signal kr_dir   : std_logic := '0';
    signal wdog_cnt : unsigned(30 downto 0) := (others => '0');
    constant WDOG_MAX : unsigned(30 downto 0) :=
        to_unsigned(720_000_000 - 1, 31);  -- 60s @ 12 MHz

    signal fail_code  : unsigned(2 downto 0) := (others => '0');
    signal fail_state : unsigned(3 downto 0) := (others => '0');

    -- Debug: pipeline progress from gpu_top
    signal gpu_dbg_progress : std_logic_vector(3 downto 0);
    signal gpu_sm0_dbg_state : std_logic_vector(4 downto 0);

    ---------------------------------------------------------------------------
    -- Reset wait counter
    ---------------------------------------------------------------------------
    signal rst_wait : unsigned(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- gpu_top sideband signals
    ---------------------------------------------------------------------------
    signal qm_load_qid   : std_logic_vector(4 downto 0) := (others => '0');
    signal qm_load_valid : std_logic := '0';
    -- Queue descriptor fields (decomposed — GHDL synthesis workaround)
    signal qd_ring_base    : std_logic_vector(63 downto 0) := (others => '0');
    signal qd_ring_size    : std_logic_vector(31 downto 0) := (others => '0');
    signal qd_q_flags      : std_logic_vector(31 downto 0) := (others => '0');
    signal qd_rptr         : std_logic_vector(31 downto 0) := (others => '0');
    signal qd_wptr         : std_logic_vector(31 downto 0) := (others => '0');
    signal qd_doorbell_seq : std_logic_vector(31 downto 0) := (others => '0');
    signal qd_fence_addr   : std_logic_vector(63 downto 0) := (others => '0');
    signal qd_user_data    : std_logic_vector(63 downto 0) := (others => '0');
    signal db_ext_addr   : std_logic_vector(4 downto 0) := (others => '0');
    signal db_ext_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal db_ext_wen    : std_logic := '0';
    signal gpu_sm0_done  : std_logic;
    signal gpu_copy_done : std_logic;
    signal gpu_fault     : std_logic;

    ---------------------------------------------------------------------------
    -- Ring pointer tracking (monotonic byte offsets, wraps via ring_size mask)
    ---------------------------------------------------------------------------
    signal gfxc_rptr : unsigned(31 downto 0) := (others => '0');
    signal copy_rptr : unsigned(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Command ring loading state
    ---------------------------------------------------------------------------
    signal cmd_dw_idx   : natural range 0 to 15 := 0;
    signal cmd_byte_sel : natural range 0 to 3 := 0;

    ---------------------------------------------------------------------------
    -- AXI bus (gpu_top DMA master → BRAM)
    ---------------------------------------------------------------------------
    signal axi_m2s : axi4_m2s_t;
    signal axi_s2m : axi4_s2m_t;

    ---------------------------------------------------------------------------
    -- Helper functions
    ---------------------------------------------------------------------------
    function is_copy_phase_fn(ph : unsigned) return boolean is
    begin
        return to_integer(ph) = 5;
    end function;

    function get_hdr_word(ph : unsigned; idx : natural)
        return std_logic_vector
    is
    begin
        case to_integer(ph) is
            when 1 | 2 | 3 => return KOBJ_HDR(idx);
            when 4          => return KOBJ_HDR4(idx);
            when others     => return x"00000000";
        end case;
    end function;

    function get_code_len(ph : unsigned) return natural is
    begin
        case to_integer(ph) is
            when 1      => return KERN1_CODE'length;
            when 2      => return KERN2_CODE'length;
            when 3      => return KERN3_CODE'length;
            when 4      => return KERN4_CODE'length;
            when others => return 0;
        end case;
    end function;

    function get_code_word(ph : unsigned; idx : natural)
        return std_logic_vector
    is
    begin
        case to_integer(ph) is
            when 1 =>
                if idx < KERN1_CODE'length then return KERN1_CODE(idx);
                else return x"00000000"; end if;
            when 2 =>
                if idx < KERN2_CODE'length then return KERN2_CODE(idx);
                else return x"00000000"; end if;
            when 3 =>
                if idx < KERN3_CODE'length then return KERN3_CODE(idx);
                else return x"00000000"; end if;
            when 4 =>
                if idx < KERN4_CODE'length then return KERN4_CODE(idx);
                else return x"00000000"; end if;
            when others => return x"00000000";
        end case;
    end function;

    function get_input_len(ph : unsigned) return natural is
    begin
        case to_integer(ph) is
            when 2      => return KERN2_INPUT'length;
            when others => return 0;
        end case;
    end function;

    function get_input_word(ph : unsigned; idx : natural)
        return std_logic_vector
    is
    begin
        case to_integer(ph) is
            when 2 =>
                if idx < KERN2_INPUT'length then return KERN2_INPUT(idx);
                else return x"00000000"; end if;
            when others => return x"00000000";
        end case;
    end function;

    function get_expect_len(ph : unsigned) return natural is
    begin
        case to_integer(ph) is
            when 1      => return G_LANES;
            when 2      => return KERN2_EXPECT'length;
            when 3      => return KERN3_EXPECT'length;
            when 4      => return KERN4_EXPECT'length;
            when 5      => return KERN5_EXPECT'length;
            when others => return 0;
        end case;
    end function;

    function get_expect_word(ph : unsigned; idx : natural)
        return std_logic_vector
    is
    begin
        case to_integer(ph) is
            when 1 =>
                return std_logic_vector(to_unsigned(idx, 32));
            when 2 =>
                if idx < KERN2_EXPECT'length then return KERN2_EXPECT(idx);
                else return x"00000000"; end if;
            when 3 =>
                if idx < KERN3_EXPECT'length then return KERN3_EXPECT(idx);
                else return x"00000000"; end if;
            when 4 =>
                if idx < KERN4_EXPECT'length then return KERN4_EXPECT(idx);
                else return x"00000000"; end if;
            when 5 =>
                if idx < KERN5_EXPECT'length then return KERN5_EXPECT(idx);
                else return x"00000000"; end if;
            when others => return x"00000000";
        end case;
    end function;

    -- Get command ring DWORD for current phase and index
    function get_cmd_word(ph : unsigned; idx : natural)
        return std_logic_vector
    is
    begin
        if is_copy_phase_fn(ph) then
            if idx < FILL_CMD'length then return FILL_CMD(idx);
            else return x"00000000"; end if;
        else
            if idx < DISPATCH_CMD'length then return DISPATCH_CMD(idx);
            else return x"00000000"; end if;
        end if;
    end function;

    function get_cmd_len(ph : unsigned) return natural is
    begin
        if is_copy_phase_fn(ph) then return FILL_DW;
        else return DISPATCH_DW;
        end if;
    end function;

begin

    ---------------------------------------------------------------------------
    -- Reset synchronizer
    ---------------------------------------------------------------------------
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            rst_sr <= rst_sr(2 downto 0) & (not pll_lock);
        end if;
    end process;
    rst <= rst_sr(3);

    ---------------------------------------------------------------------------
    -- Heartbeat (free-running)
    ---------------------------------------------------------------------------
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            hb_cnt <= hb_cnt + 1;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Knight rider (active in ST_PASS)
    ---------------------------------------------------------------------------
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if state = ST_PASS then
                kr_cnt <= kr_cnt + 1;
                if kr_cnt = 0 then
                    if kr_dir = '0' then
                        kr_reg <= kr_reg(5 downto 0) & '0';
                        if kr_reg(5) = '1' then kr_dir <= '1'; end if;
                    else
                        kr_reg <= '0' & kr_reg(6 downto 1);
                        if kr_reg(1) = '1' then kr_dir <= '0'; end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- LED output (active-low)
    ---------------------------------------------------------------------------
    process(state, test_num, hb_cnt, kr_reg, fail_code, fail_state)
    begin
        if state = ST_PASS then
            led_o <= not (hb_cnt(24) & kr_reg);
        elsif state = ST_FAIL then
            led_o <= not (hb_cnt(24) & std_logic_vector(fail_code) &
                          std_logic_vector(fail_state));
        else
            led_o <= not (hb_cnt(24) & std_logic_vector(test_num));
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- BRAM instance (16KB)
    ---------------------------------------------------------------------------
    u_bram : entity work.eth_bram_axi_slave
        generic map (G_ADDR_BITS => BRAM_ADDR_BITS)
        port map (
            clk      => sys_clk,
            rst      => rst,
            axi_in   => axi_m2s,
            axi_out  => axi_s2m,
            da_addr  => da_addr,
            da_wdata => da_wdata,
            da_wen   => da_wen,
            da_rdata => da_rdata
        );

    ---------------------------------------------------------------------------
    -- gpu_top instance (full command pipeline, no graphics)
    ---------------------------------------------------------------------------
    u_gpu : entity work.gpu_top
        generic map (
            G_NUM_SM      => 1,
            G_LANES       => G_LANES,
            G_WAVES       => G_WAVES,
            G_REGS        => G_REGS,
            G_SHARED_MEM  => G_SHARED_MEM,
            G_ENABLE_GFX  => false
        )
        port map (
            clk            => sys_clk,
            rst            => rst,
            -- AXI4-Lite slave: tie idle (no host MMIO)
            s_axi_in       => AXIL_SLAVE_IN_INIT,
            s_axi_out      => open,
            -- AXI4 master → BRAM
            m_axi_out      => axi_m2s,
            m_axi_in       => axi_s2m,
            -- MSI-X / PCIe: use defaults (open/init)
            msi_axi_out    => open,
            cfg_rdata       => open,
            bar0_base       => open,
            bar0_enabled    => open,
            bus_master_en   => open,
            vid_hsync       => open,
            vid_vsync       => open,
            vid_active      => open,
            vid_pixel       => open,
            irq             => open,
            -- Test sideband
            qm_load_qid    => qm_load_qid,
            qm_load_desc   => (ring_base => qd_ring_base,
                               ring_size => qd_ring_size,
                               q_flags   => qd_q_flags,
                               rptr      => qd_rptr,
                               wptr      => qd_wptr,
                               doorbell_seq => qd_doorbell_seq,
                               fence_addr   => qd_fence_addr,
                               user_data    => qd_user_data),
            qm_load_valid  => qm_load_valid,
            db_ext_addr     => db_ext_addr,
            db_ext_wdata    => db_ext_wdata,
            db_ext_wen      => db_ext_wen,
            sm0_done_out    => gpu_sm0_done,
            copy_done_out   => gpu_copy_done,
            fault_out       => gpu_fault,
            dbg_progress    => gpu_dbg_progress,
            sm0_dbg_state   => gpu_sm0_dbg_state
        );

    ---------------------------------------------------------------------------
    -- Main FSM
    ---------------------------------------------------------------------------
    process(sys_clk)
        variable addr_v   : unsigned(BRAM_ADDR_BITS-1 downto 0);
        variable cur_word : std_logic_vector(31 downto 0);
        variable ring_off : unsigned(9 downto 0);  -- offset within 1KB ring
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                state          <= ST_RESET_WAIT;
                test_num       <= (others => '0');
                phase          <= x"1";
                word_idx       <= 0;
                byte_sel       <= 0;
                da_wen         <= '0';
                da_addr        <= (others => '0');
                da_wdata       <= (others => '0');
                qm_load_valid  <= '0';
                qm_load_qid   <= (others => '0');
                qd_ring_base    <= (others => '0');
                qd_ring_size    <= (others => '0');
                qd_q_flags      <= (others => '0');
                qd_rptr         <= (others => '0');
                qd_wptr         <= (others => '0');
                qd_doorbell_seq <= (others => '0');
                qd_fence_addr   <= (others => '0');
                qd_user_data    <= (others => '0');
                db_ext_wen     <= '0';
                db_ext_addr    <= (others => '0');
                db_ext_wdata   <= (others => '0');
                gfxc_rptr      <= (others => '0');
                copy_rptr      <= (others => '0');
                cmd_dw_idx     <= 0;
                cmd_byte_sel   <= 0;
                verify_idx     <= 0;
                verify_byte    <= 0;
                verify_base    <= to_unsigned(16#100#, BRAM_ADDR_BITS);
                rst_wait       <= (others => '0');
                wdog_cnt       <= (others => '0');
            else
                -- Default: clear pulse signals
                da_wen        <= '0';
                qm_load_valid <= '0';
                db_ext_wen    <= '0';

                -- Watchdog (not in PASS/FAIL/RESET_WAIT)
                if state /= ST_PASS and state /= ST_FAIL and
                   state /= ST_RESET_WAIT then
                    if wdog_cnt = WDOG_MAX then
                        fail_code <= "0" & gpu_sm0_dbg_state(4) & "1";  -- watchdog, bit1=sm_state[4]
                        fail_state <= unsigned(gpu_sm0_dbg_state(3 downto 0));
                        state <= ST_FAIL;
                    else
                        wdog_cnt <= wdog_cnt + 1;
                    end if;
                end if;

                case state is
                    -------------------------------------------------------
                    -- Wait for PLL lock + reset settle
                    -------------------------------------------------------
                    when ST_RESET_WAIT =>
                        rst_wait <= rst_wait + 1;
                        if rst_wait(7) = '1' then
                            state <= ST_QM_LOAD_0;
                        end if;

                    -------------------------------------------------------
                    -- Load queue 0 descriptor (GFXC)
                    -------------------------------------------------------
                    when ST_QM_LOAD_0 =>
                        qm_load_qid    <= "00000";
                        qd_ring_base   <= x"0000000000000400";
                        qd_ring_size   <= RING_SIZE;
                        qd_q_flags     <= x"00000101"; -- ENABLE | CLASS_GFXC
                        qd_rptr        <= (others => '0');
                        qd_wptr        <= (others => '0');
                        qd_doorbell_seq <= (others => '0');
                        qd_fence_addr  <= (others => '0');
                        qd_user_data   <= (others => '0');
                        qm_load_valid  <= '1';
                        state <= ST_QM_LOAD_1;

                    -------------------------------------------------------
                    -- Load queue 1 descriptor (COPY)
                    -------------------------------------------------------
                    when ST_QM_LOAD_1 =>
                        qm_load_qid <= "00001";
                        qd_ring_base   <= x"0000000000000800";
                        qd_ring_size   <= RING_SIZE;
                        qd_q_flags     <= x"00000401"; -- ENABLE | CLASS_COPY
                        qd_rptr        <= (others => '0');
                        qd_wptr        <= (others => '0');
                        qd_doorbell_seq <= (others => '0');
                        qd_fence_addr  <= (others => '0');
                        qd_user_data   <= (others => '0');
                        qm_load_valid <= '1';
                        -- Start first compute phase
                        phase    <= x"1";
                        test_num <= "0000001";
                        word_idx <= 0;
                        byte_sel <= 0;
                        state    <= ST_LOAD_HDR;

                    -------------------------------------------------------
                    -- Load kernel header (8 words = 32 bytes) to BRAM[0x0000]
                    -------------------------------------------------------
                    when ST_LOAD_HDR =>
                        cur_word := get_hdr_word(phase, word_idx);

                        addr_v := to_unsigned(word_idx * 4 + byte_sel, 14);
                        da_addr  <= std_logic_vector(addr_v);
                        case byte_sel is
                            when 0 => da_wdata <= cur_word(7 downto 0);
                            when 1 => da_wdata <= cur_word(15 downto 8);
                            when 2 => da_wdata <= cur_word(23 downto 16);
                            when 3 => da_wdata <= cur_word(31 downto 24);
                        end case;
                        da_wen <= '1';

                        if byte_sel = 3 then
                            byte_sel <= 0;
                            if word_idx = 7 then
                                word_idx <= 0;
                                state    <= ST_LOAD_CODE;
                            else
                                word_idx <= word_idx + 1;
                            end if;
                        else
                            byte_sel <= byte_sel + 1;
                        end if;

                    -------------------------------------------------------
                    -- Load kernel code to BRAM[0x0020]
                    -------------------------------------------------------
                    when ST_LOAD_CODE =>
                        cur_word := get_code_word(phase, word_idx);

                        addr_v := to_unsigned(16#20# + word_idx * 4 + byte_sel,
                                              14);
                        da_addr  <= std_logic_vector(addr_v);
                        case byte_sel is
                            when 0 => da_wdata <= cur_word(7 downto 0);
                            when 1 => da_wdata <= cur_word(15 downto 8);
                            when 2 => da_wdata <= cur_word(23 downto 16);
                            when 3 => da_wdata <= cur_word(31 downto 24);
                        end case;
                        da_wen <= '1';

                        if byte_sel = 3 then
                            byte_sel <= 0;
                            if word_idx = get_code_len(phase) - 1 then
                                word_idx <= 0;
                                if get_input_len(phase) > 0 then
                                    state <= ST_LOAD_INPUT;
                                else
                                    state <= ST_CLEAR_OUTPUT;
                                end if;
                            else
                                word_idx <= word_idx + 1;
                            end if;
                        else
                            byte_sel <= byte_sel + 1;
                        end if;

                    -------------------------------------------------------
                    -- Load input data to BRAM[0x0200]
                    -------------------------------------------------------
                    when ST_LOAD_INPUT =>
                        cur_word := get_input_word(phase, word_idx);

                        addr_v := to_unsigned(16#200# + word_idx * 4 + byte_sel,
                                              14);
                        da_addr  <= std_logic_vector(addr_v);
                        case byte_sel is
                            when 0 => da_wdata <= cur_word(7 downto 0);
                            when 1 => da_wdata <= cur_word(15 downto 8);
                            when 2 => da_wdata <= cur_word(23 downto 16);
                            when 3 => da_wdata <= cur_word(31 downto 24);
                        end case;
                        da_wen <= '1';

                        if byte_sel = 3 then
                            byte_sel <= 0;
                            if word_idx = get_input_len(phase) - 1 then
                                word_idx <= 0;
                                state    <= ST_CLEAR_OUTPUT;
                            else
                                word_idx <= word_idx + 1;
                            end if;
                        else
                            byte_sel <= byte_sel + 1;
                        end if;

                    -------------------------------------------------------
                    -- Clear output buffer at BRAM[0x0100] (G_LANES words)
                    -------------------------------------------------------
                    when ST_CLEAR_OUTPUT =>
                        addr_v := to_unsigned(16#100# + word_idx * 4 + byte_sel,
                                              14);
                        da_addr  <= std_logic_vector(addr_v);
                        da_wdata <= x"00";
                        da_wen   <= '1';

                        if byte_sel = 3 then
                            byte_sel <= 0;
                            if word_idx = G_LANES - 1 then
                                word_idx     <= 0;
                                cmd_dw_idx   <= 0;
                                cmd_byte_sel <= 0;
                                state        <= ST_LOAD_CMD_RING;
                            else
                                word_idx <= word_idx + 1;
                            end if;
                        else
                            byte_sel <= byte_sel + 1;
                        end if;

                    -------------------------------------------------------
                    -- Write command to BRAM ring buffer
                    -------------------------------------------------------
                    when ST_LOAD_CMD_RING =>
                        cur_word := get_cmd_word(phase, cmd_dw_idx);

                        -- Compute BRAM address: ring_base + (rptr mod ring_size) + dw offset
                        if is_copy_phase_fn(phase) then
                            ring_off := copy_rptr(9 downto 0);
                            addr_v := COPY_RING_BASE +
                                resize(ring_off, 14) +
                                to_unsigned(cmd_dw_idx * 4 + cmd_byte_sel, 14);
                        else
                            ring_off := gfxc_rptr(9 downto 0);
                            addr_v := GFXC_RING_BASE +
                                resize(ring_off, 14) +
                                to_unsigned(cmd_dw_idx * 4 + cmd_byte_sel, 14);
                        end if;

                        da_addr <= std_logic_vector(addr_v);
                        case cmd_byte_sel is
                            when 0 => da_wdata <= cur_word(7 downto 0);
                            when 1 => da_wdata <= cur_word(15 downto 8);
                            when 2 => da_wdata <= cur_word(23 downto 16);
                            when 3 => da_wdata <= cur_word(31 downto 24);
                        end case;
                        da_wen <= '1';

                        if cmd_byte_sel = 3 then
                            cmd_byte_sel <= 0;
                            if cmd_dw_idx = get_cmd_len(phase) - 1 then
                                cmd_dw_idx <= 0;
                                state      <= ST_DOORBELL;
                            else
                                cmd_dw_idx <= cmd_dw_idx + 1;
                            end if;
                        else
                            cmd_byte_sel <= cmd_byte_sel + 1;
                        end if;

                    -------------------------------------------------------
                    -- Ring doorbell with new wptr
                    -------------------------------------------------------
                    when ST_DOORBELL =>
                        if is_copy_phase_fn(phase) then
                            db_ext_addr  <= "00001";  -- queue 1
                            db_ext_wdata <= std_logic_vector(
                                copy_rptr + to_unsigned(FILL_BYTES, 32));
                            copy_rptr <= copy_rptr +
                                to_unsigned(FILL_BYTES, 32);
                        else
                            db_ext_addr  <= "00000";  -- queue 0
                            db_ext_wdata <= std_logic_vector(
                                gfxc_rptr + to_unsigned(DISPATCH_BYTES, 32));
                            gfxc_rptr <= gfxc_rptr +
                                to_unsigned(DISPATCH_BYTES, 32);
                        end if;
                        db_ext_wen <= '1';
                        state <= ST_WAIT_GPU_DONE;

                    -------------------------------------------------------
                    -- Wait for GPU completion or fault
                    -------------------------------------------------------
                    when ST_WAIT_GPU_DONE =>
                        if gpu_fault = '1' then
                            fail_code  <= "010";  -- fault
                            fail_state <= phase;
                            state <= ST_FAIL;
                        elsif is_copy_phase_fn(phase) then
                            if gpu_copy_done = '1' then
                                verify_idx  <= 0;
                                verify_byte <= 0;
                                verify_base <=
                                    to_unsigned(16#1000#, BRAM_ADDR_BITS);
                                state <= ST_VERIFY_SETUP;
                            end if;
                        else
                            if gpu_sm0_done = '1' then
                                verify_idx  <= 0;
                                verify_byte <= 0;
                                verify_base <=
                                    to_unsigned(16#100#, BRAM_ADDR_BITS);
                                state <= ST_VERIFY_SETUP;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- Verify: set up DA read address
                    -------------------------------------------------------
                    when ST_VERIFY_SETUP =>
                        addr_v := verify_base +
                                  to_unsigned(verify_idx * 4 + verify_byte, 14);
                        da_addr <= std_logic_vector(addr_v);
                        da_wen  <= '0';
                        expect_word <= get_expect_word(phase, verify_idx);
                        state   <= ST_VERIFY_PRIME;

                    -------------------------------------------------------
                    -- Verify: wait 1 cycle for BRAM read latency
                    -------------------------------------------------------
                    when ST_VERIFY_PRIME =>
                        state <= ST_VERIFY_READ;

                    -------------------------------------------------------
                    -- Verify: compare DA read data
                    -------------------------------------------------------
                    when ST_VERIFY_READ =>
                        case verify_byte is
                            when 0 =>
                                if da_rdata /= expect_word(7 downto 0) then
                                    fail_code <= "100";
                                    fail_state <= phase;
                                    state <= ST_FAIL;
                                end if;
                            when 1 =>
                                if da_rdata /= expect_word(15 downto 8) then
                                    fail_code <= "100";
                                    fail_state <= phase;
                                    state <= ST_FAIL;
                                end if;
                            when 2 =>
                                if da_rdata /= expect_word(23 downto 16) then
                                    fail_code <= "100";
                                    fail_state <= phase;
                                    state <= ST_FAIL;
                                end if;
                            when 3 =>
                                if da_rdata /= expect_word(31 downto 24) then
                                    fail_code <= "100";
                                    fail_state <= phase;
                                    state <= ST_FAIL;
                                end if;
                        end case;

                        if state /= ST_FAIL then
                            if verify_byte = 3 then
                                verify_byte <= 0;
                                if verify_idx = get_expect_len(phase) - 1 then
                                    state <= ST_NEXT_PHASE;
                                else
                                    verify_idx <= verify_idx + 1;
                                    state      <= ST_VERIFY_SETUP;
                                end if;
                            else
                                verify_byte <= verify_byte + 1;
                                state       <= ST_VERIFY_SETUP;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- Advance to next phase or PASS
                    -------------------------------------------------------
                    when ST_NEXT_PHASE =>
                        if phase = to_unsigned(NUM_PHASES, 4) then
                            state <= ST_PASS;
                        else
                            phase    <= phase + 1;
                            test_num <= test_num + 1;
                            wdog_cnt <= (others => '0');
                            if is_copy_phase_fn(phase + 1) then
                                -- Copy phase: no kernel load, go straight to ring
                                cmd_dw_idx   <= 0;
                                cmd_byte_sel <= 0;
                                state <= ST_LOAD_CMD_RING;
                            else
                                -- Compute phase: load kernel first
                                word_idx <= 0;
                                byte_sel <= 0;
                                state    <= ST_LOAD_HDR;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when ST_PASS =>
                        null;

                    when ST_FAIL =>
                        null;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
