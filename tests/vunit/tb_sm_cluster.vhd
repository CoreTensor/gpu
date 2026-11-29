-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_cluster.vhd
-- Standard: VHDL-2008
-- Testbench for SM cluster (integrated streaming multiprocessor)
-- Smoke test: 3-instruction kernel (SREG + ADDI + RET), single workgroup

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_sm_cluster is
end entity tb_sm_cluster;

architecture sim of tb_sm_cluster is

    ---------------------------------------------------------------------------
    -- Constants
    ---------------------------------------------------------------------------
    constant MEM_SIZE : natural := 65536;  -- 64KB byte array

    -- Kernel code at address 0x1000
    constant KERNEL_BASE : natural := 16#1000#;

    -- Instruction encodings (R3: [7:0]=opc, [13:8]=rD, [19:14]=rA,
    -- [25:20]=rB, [31:26]=subop; Imm12: [7:0]=opc, [13:8]=rD,
    -- [19:14]=rA, [31:20]=imm12)
    --
    -- SREG r0, lane_id: opc=0x60, rD=0, rA=0(sreg_idx), rB=0, subop=0
    constant INST_SREG_R0_LANEID : std_logic_vector(31 downto 0) := x"00000060";
    -- ADDI r0, r0, 100: opc=0x70, rD=0, rA=0, imm12=100(0x064)
    -- imm12[31:20]=0x064, rA[19:14]=0, rD[13:8]=0, opc[7:0]=0x70
    constant INST_ADDI_R0_100    : std_logic_vector(31 downto 0) := x"06400070";
    -- RET: opc=0x22, rest=0
    constant INST_RET            : std_logic_vector(31 downto 0) := x"00000022";

    ---------------------------------------------------------------------------
    -- DUT signals
    ---------------------------------------------------------------------------
    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Workgroup input
    signal wg_valid   : std_logic := '0';
    signal wg_desc    : workgroup_desc_t := WORKGROUP_DESC_INIT;
    signal wg_ready   : std_logic;

    -- DMA read channel (ifetch + LSU reads)
    signal dma_rd_req   : dma_rd_req_t;
    signal dma_rd_resp  : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- DMA write channel (LSU writes)
    signal dma_wr_req   : dma_wr_req_t;
    signal dma_wr_data  : dma_wr_data_t;
    signal dma_wr_resp  : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- Completion
    signal done_valid  : std_logic;
    signal done_wg_id_x : std_logic_vector(15 downto 0);
    signal done_wg_id_y : std_logic_vector(15 downto 0);
    signal done_wg_id_z : std_logic_vector(15 downto 0);

    -- Fault
    signal fault_valid  : std_logic;
    signal fault_reason : std_logic_vector(31 downto 0);

    -- Status
    signal busy : std_logic;

    ---------------------------------------------------------------------------
    -- Memory model
    ---------------------------------------------------------------------------
    type mem_byte_t is array (0 to MEM_SIZE - 1) of std_logic_vector(7 downto 0);

    -- Initialize memory with kernel code at KERNEL_BASE
    impure function init_mem return mem_byte_t is
        variable m : mem_byte_t := (others => x"00");

        procedure store_word(addr : natural; w : std_logic_vector(31 downto 0)) is
        begin
            m(addr + 0) := w( 7 downto  0);
            m(addr + 1) := w(15 downto  8);
            m(addr + 2) := w(23 downto 16);
            m(addr + 3) := w(31 downto 24);
        end procedure;
    begin
        -- 3-instruction kernel at 0x1000
        store_word(KERNEL_BASE + 0, INST_SREG_R0_LANEID);
        store_word(KERNEL_BASE + 4, INST_ADDI_R0_100);
        store_word(KERNEL_BASE + 8, INST_RET);
        return m;
    end function;

    signal mem : mem_byte_t := init_mem;

    -- Track fault assertions
    signal fault_seen : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Procedures
    ---------------------------------------------------------------------------
    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    ---------------------------------------------------------------------------
    -- Clock
    ---------------------------------------------------------------------------
    clk <= not clk after 5 ns;

    ---------------------------------------------------------------------------
    -- Watchdog (100us for complex pipeline test)
    ---------------------------------------------------------------------------
    watchdog : process
    begin
        wait for 100 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    ---------------------------------------------------------------------------
    -- DUT instantiation
    ---------------------------------------------------------------------------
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
    -- Unified DMA responder (single process to avoid dual-driver issues)
    -- Responds to DMA read requests by reading from the mem byte array.
    -- Also handles DMA write requests (accept and ack, no actual store
    -- needed for this test).
    ---------------------------------------------------------------------------
    dma_resp : process(clk)
        variable addr_v  : unsigned(63 downto 0);
        variable byte_v  : natural;
        variable beat    : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_rd_resp  <= DMA_RD_RESP_INIT;
                dma_wr_resp  <= DMA_WR_RESP_INIT;
            else
                -- Default: deassert data_valid each cycle (pulse)
                dma_rd_resp.data_valid  <= '0';
                dma_rd_resp.data_last   <= '0';
                dma_rd_resp.rresp_error <= '0';
                dma_wr_resp.bresp_valid <= '0';
                dma_wr_resp.bresp_error <= '0';

                ---------------------------------------------------------------
                -- DMA Read: always ready, respond with data in next cycle
                ---------------------------------------------------------------
                dma_rd_resp.ready      <= '1';
                dma_rd_resp.data_ready <= '1';

                if dma_rd_req.valid = '1' then
                    -- Build 128-bit (16-byte) beat from memory
                    addr_v := unsigned(dma_rd_req.addr);
                    byte_v := to_integer(addr_v(15 downto 0));  -- wrap to 64KB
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

                ---------------------------------------------------------------
                -- DMA Write: always ready, ack writes immediately
                ---------------------------------------------------------------
                dma_wr_resp.req_ready  <= '1';
                dma_wr_resp.data_ready <= '1';

                if dma_wr_data.valid = '1' and dma_wr_data.last = '1' then
                    dma_wr_resp.bresp_valid <= '1';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Fault monitor: track if fault_valid was ever asserted
    ---------------------------------------------------------------------------
    fault_mon : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                fault_seen <= '0';
            elsif fault_valid = '1' then
                fault_seen <= '1';
                report "FAULT detected: reason=" &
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
    begin
        -- Reset
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Simple kernel execution
        -- Kernel: SREG r0,lane_id / ADDI r0,r0,100 / RET
        -- group_x=16, group_y=1, group_z=1 => 16 threads => 1 wave
        -----------------------------------------------------------------
        report "Test 1: Simple kernel execution (SREG + ADDI + RET)";

        -- Build workgroup descriptor
        wg_desc.wg_id_x      <= x"0000";
        wg_desc.wg_id_y      <= x"0000";
        wg_desc.wg_id_z      <= x"0000";
        wg_desc.kernel_addr  <= x"0000000000001000";
        wg_desc.param_addr   <= (others => '0');
        wg_desc.desc_root    <= (others => '0');
        wg_desc.group_x      <= x"0010";  -- 16 threads
        wg_desc.group_y      <= x"0001";
        wg_desc.group_z      <= x"0001";
        wg_desc.max_regs     <= "001000";  -- 8 regs
        wg_desc.shared_bytes <= x"0000";
        wg_desc.entry_pc     <= x"00000000";  -- offset 0 from kernel_addr
        wg_desc.num_waves    <= x"1";

        -- Issue workgroup
        wg_valid <= '1';
        -- Wait for handshake
        for i in 1 to 1000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' and wg_ready = '1' then
                exit;
            end if;
            check(i < 1000, "Test1: timeout waiting for wg_ready");
        end loop;
        wg_valid <= '0';

        -- Wait for done_valid
        for i in 1 to 5000 loop
            wait until rising_edge(clk);
            if done_valid = '1' then
                exit;
            end if;
            check(i < 5000, "Test1: timeout waiting for done_valid");
        end loop;

        -- Check results
        check(done_valid = '1', "Test1: done_valid asserted");
        check(done_wg_id_x = x"0000", "Test1: done_wg_id_x = 0");
        check(fault_seen = '0', "Test1: no faults during execution");

        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL SM_CLUSTER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
