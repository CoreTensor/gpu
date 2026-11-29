-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_cluster_ops.vhd
-- Standard: VHDL-2008
-- Integration tests for sm_cluster: BRA, LDW, STW, CMP+PBRA

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_sm_cluster_ops is
end entity tb_sm_cluster_ops;

architecture sim of tb_sm_cluster_ops is

    constant MEM_SIZE : natural := 65536;

    ---------------------------------------------------------------------------
    -- Instruction encodings
    ---------------------------------------------------------------------------
    -- BRA +2: opcode=0x20, imm18=2
    constant INST_BRA_PLUS2     : std_logic_vector(31 downto 0) := x"00008020";
    -- Illegal instruction
    constant INST_ILLEGAL       : std_logic_vector(31 downto 0) := x"FFFFFFFF";
    -- RET: opcode=0x22
    constant INST_RET           : std_logic_vector(31 downto 0) := x"00000022";
    -- SREG r0, lane_id: opcode=0x60, rD=0, rA=0
    constant INST_SREG_R0_LID  : std_logic_vector(31 downto 0) := x"00000060";
    -- CMP.EQ p0, r0, r1: opcode=0x10, rD=0, rA=0, rB=1, subop=CMP_EQ(0)
    constant INST_CMP_EQ_P0    : std_logic_vector(31 downto 0) := x"00100010";
    -- PBRA p0, +64: opcode=0x21, imm18=64 (inst[20]=1, rD=0→p0, target=PC+256)
    constant INST_PBRA_P0_64   : std_logic_vector(31 downto 0) := x"00100021";
    -- ADDI r1, r0, 256: opcode=0x70, rD=1, rA=0, imm12=256(0x100)
    -- (sets r1=256 for use as LSU size parameter via rB field)
    constant INST_ADDI_R1_256  : std_logic_vector(31 downto 0) := x"10000170";
    -- LDW r0, [r0+1]: opcode=0x30, rD=0, rA=0, imm12=1
    -- (imm12[5:0]=1 → rB=r1 → size=256)
    constant INST_LDW_R0_OFF1  : std_logic_vector(31 downto 0) := x"00100030";
    -- STW r0, [r0+1]: opcode=0x33, rD=0, rA=0, imm12=1
    -- (imm12[5:0]=1 → rB=r1 → size=256)
    constant INST_STW_R0_OFF1  : std_logic_vector(31 downto 0) := x"00100033";

    ---------------------------------------------------------------------------
    -- Kernel base addresses
    ---------------------------------------------------------------------------
    constant KERN_BRA_BASE  : natural := 16#1000#;
    constant KERN_LDW_BASE  : natural := 16#2000#;
    constant KERN_STW_BASE  : natural := 16#3000#;
    constant KERN_PBRA_BASE : natural := 16#4000#;

    ---------------------------------------------------------------------------
    -- DUT signals
    ---------------------------------------------------------------------------
    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal wg_valid   : std_logic := '0';
    signal wg_desc    : workgroup_desc_t := WORKGROUP_DESC_INIT;
    signal wg_ready   : std_logic;

    signal dma_rd_req   : dma_rd_req_t;
    signal dma_rd_resp  : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal dma_wr_req   : dma_wr_req_t;
    signal dma_wr_data  : dma_wr_data_t;
    signal dma_wr_resp  : dma_wr_resp_t := DMA_WR_RESP_INIT;

    signal done_valid   : std_logic;
    signal done_wg_id_x : std_logic_vector(15 downto 0);
    signal done_wg_id_y : std_logic_vector(15 downto 0);
    signal done_wg_id_z : std_logic_vector(15 downto 0);

    signal fault_valid  : std_logic;
    signal fault_reason : std_logic_vector(31 downto 0);

    signal busy : std_logic;

    ---------------------------------------------------------------------------
    -- Memory model
    ---------------------------------------------------------------------------
    type mem_byte_t is array (0 to MEM_SIZE - 1) of std_logic_vector(7 downto 0);

    impure function init_mem return mem_byte_t is
        variable m : mem_byte_t := (others => x"00");
        procedure sw(addr : natural; w : std_logic_vector(31 downto 0)) is
        begin
            m(addr + 0) := w( 7 downto  0);
            m(addr + 1) := w(15 downto  8);
            m(addr + 2) := w(23 downto 16);
            m(addr + 3) := w(31 downto 24);
        end procedure;
    begin
        -- Kernel A (BRA test): BRA +2 / ILLEGAL / RET
        sw(KERN_BRA_BASE + 0, INST_BRA_PLUS2);
        sw(KERN_BRA_BASE + 4, INST_ILLEGAL);
        sw(KERN_BRA_BASE + 8, INST_RET);

        -- Kernel B (LDW test): ADDI r1,r0,256 / LDW r0,[r0+1] / RET
        -- r1=256 provides buffer size for LSU bounds check (rB=r1 via imm12[5:0]=1)
        sw(KERN_LDW_BASE + 0, INST_ADDI_R1_256);
        sw(KERN_LDW_BASE + 4, INST_LDW_R0_OFF1);
        sw(KERN_LDW_BASE + 8, INST_RET);

        -- Kernel C (STW test): ADDI r1,r0,256 / STW r0,[r0+1] / RET
        sw(KERN_STW_BASE + 0, INST_ADDI_R1_256);
        sw(KERN_STW_BASE + 4, INST_STW_R0_OFF1);
        sw(KERN_STW_BASE + 8, INST_RET);

        -- Kernel D (CMP+PBRA test):
        --   0x4000: SREG r0, lane_id
        --   0x4004: CMP.EQ p0, r0, r1   (p0 = lane_id == 0)
        --   0x4008: PBRA p0, +64         (target = 0x4108)
        --   0x400C: RET                  (fall-through, dead after divergence)
        --   0x4108: RET                  (taken path)
        sw(KERN_PBRA_BASE + 0, INST_SREG_R0_LID);
        sw(KERN_PBRA_BASE + 4, INST_CMP_EQ_P0);
        sw(KERN_PBRA_BASE + 8, INST_PBRA_P0_64);
        sw(KERN_PBRA_BASE + 12, INST_RET);
        sw(KERN_PBRA_BASE + 16#108#, INST_RET);

        return m;
    end function;

    signal mem : mem_byte_t := init_mem;

    signal fault_seen : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 200 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_cluster
        port map (
            clk          => clk,
            rst          => rst,
            wg_valid     => wg_valid,
            wg_desc      => wg_desc,
            wg_ready     => wg_ready,
            dma_rd_req   => dma_rd_req,
            dma_rd_resp  => dma_rd_resp,
            dma_wr_req   => dma_wr_req,
            dma_wr_data  => dma_wr_data,
            dma_wr_resp  => dma_wr_resp,
            done_valid   => done_valid,
            done_wg_id_x => done_wg_id_x,
            done_wg_id_y => done_wg_id_y,
            done_wg_id_z => done_wg_id_z,
            fault_valid  => fault_valid,
            fault_reason => fault_reason,
            busy         => busy
        );

    ---------------------------------------------------------------------------
    -- DMA responder: read from memory, accept writes
    ---------------------------------------------------------------------------
    dma_resp : process(clk)
        variable addr_v : unsigned(63 downto 0);
        variable byte_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_rd_resp <= DMA_RD_RESP_INIT;
                dma_wr_resp <= DMA_WR_RESP_INIT;
            else
                dma_rd_resp.data_valid  <= '0';
                dma_rd_resp.data_last   <= '0';
                dma_rd_resp.rresp_error <= '0';
                dma_wr_resp.bresp_valid <= '0';
                dma_wr_resp.bresp_error <= '0';

                dma_rd_resp.ready      <= '1';
                dma_rd_resp.data_ready <= '1';

                if dma_rd_req.valid = '1' then
                    addr_v := unsigned(dma_rd_req.addr);
                    byte_v := to_integer(addr_v(15 downto 0));
                    beat := (others => '0');
                    for b in 0 to 15 loop
                        if (byte_v + b) < MEM_SIZE then
                            beat(b*8+7 downto b*8) := mem(byte_v + b);
                        end if;
                    end loop;
                    dma_rd_resp.data       <= beat;
                    dma_rd_resp.data_valid <= '1';
                    dma_rd_resp.data_last  <= '1';
                end if;

                dma_wr_resp.req_ready  <= '1';
                dma_wr_resp.data_ready <= '1';

                if dma_wr_data.valid = '1' and dma_wr_data.last = '1' then
                    dma_wr_resp.bresp_valid <= '1';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Fault monitor
    ---------------------------------------------------------------------------
    fault_mon : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                fault_seen <= '0';
            elsif fault_valid = '1' then
                fault_seen <= '1';
                report "FAULT: reason=" &
                    integer'image(to_integer(unsigned(fault_reason)))
                    severity warning;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process

        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        procedure dispatch_kernel(
            kern_addr : std_logic_vector(63 downto 0);
            test_name : string
        ) is
        begin
            wg_desc.wg_id_x      <= x"0000";
            wg_desc.wg_id_y      <= x"0000";
            wg_desc.wg_id_z      <= x"0000";
            wg_desc.kernel_addr  <= kern_addr;
            wg_desc.param_addr   <= (others => '0');
            wg_desc.desc_root    <= (others => '0');
            wg_desc.group_x      <= x"0010";  -- 16 threads
            wg_desc.group_y      <= x"0001";
            wg_desc.group_z      <= x"0001";
            wg_desc.max_regs     <= "001000";  -- 8 regs
            wg_desc.shared_bytes <= x"0000";
            wg_desc.entry_pc     <= x"00000000";
            wg_desc.num_waves    <= x"1";

            wg_valid <= '1';
            for i in 1 to 1000 loop
                wait until rising_edge(clk);
                if wg_valid = '1' and wg_ready = '1' then
                    exit;
                end if;
                check(i < 1000, test_name & ": timeout wg_ready");
            end loop;
            wg_valid <= '0';

            for i in 1 to 10000 loop
                wait until rising_edge(clk);
                if done_valid = '1' or fault_valid = '1' then
                    exit;
                end if;
                check(i < 10000, test_name & ": timeout done/fault");
            end loop;
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: BRA forward skip (unconditional branch)
        -----------------------------------------------------------------
        report "Test 1: BRA forward skip";
        fault_seen <= '0';
        dispatch_kernel(x"0000000000001000", "BRA");
        check(done_valid = '1', "BRA: done_valid");
        check(fault_seen = '0', "BRA: no faults");
        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 2: LDW (load word via LSU)
        -----------------------------------------------------------------
        report "Test 2: LDW via LSU";
        fault_seen <= '0';
        dispatch_kernel(x"0000000000002000", "LDW");
        check(done_valid = '1', "LDW: done_valid");
        check(fault_seen = '0', "LDW: no faults");
        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 3: STW (store word via LSU)
        -----------------------------------------------------------------
        report "Test 3: STW via LSU";
        fault_seen <= '0';
        dispatch_kernel(x"0000000000003000", "STW");
        check(done_valid = '1', "STW: done_valid");
        check(fault_seen = '0', "STW: no faults");
        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test 4: CMP.EQ + PBRA (predicated branch with divergence)
        -----------------------------------------------------------------
        report "Test 4: CMP.EQ + PBRA divergence";
        fault_seen <= '0';
        dispatch_kernel(x"0000000000004000", "PBRA");
        check(done_valid = '1', "PBRA: done_valid");
        check(fault_seen = '0', "PBRA: no faults");
        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL SM_CLUSTER_OPS TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
