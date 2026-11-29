-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_e2e_pred_shared.vhd
-- Standard: VHDL-2008
-- E2E test: exercises predicate and shared memory opcodes
-- Covers: PAND, POR, PXOR, PNOT, PMOV, LDSW, STSW, BAR_WG, FENCE_WG, FENCE_DEV

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gpu_e2e_pred_shared is
end entity tb_gpu_e2e_pred_shared;

architecture sim of tb_gpu_e2e_pred_shared is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal queue_valid     : std_logic := '0';
    signal queue_qid       : std_logic_vector(4 downto 0) := (others => '0');
    signal queue_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal queue_ring_size : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_rptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_wptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_accept    : std_logic;
    signal queue_release   : std_logic;
    signal queue_new_rptr  : std_logic_vector(31 downto 0);

    signal cs_dma_rd_req  : dma_rd_req_t;
    signal cs_dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    signal cs_cmd_valid  : std_logic;
    signal cs_cmd_header : cmd_header_t;
    signal cs_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_cmd_ready  : std_logic;

    signal cf_cmd_valid  : std_logic;
    signal cf_cmd_ready  : std_logic;
    signal cf_dma_rd_req : dma_rd_req_t;
    signal cf_dma_rd_resp: dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal cf_wg_valid   : std_logic;
    signal cf_wg_desc    : workgroup_desc_t;
    signal cf_wg_ready   : std_logic;
    signal cf_fault_valid: std_logic;
    signal cf_fault_reason: std_logic_vector(31 downto 0);
    signal cf_busy       : std_logic;

    signal sm_dma_rd_req  : dma_rd_req_t;
    signal sm_dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal sm_dma_wr_req  : dma_wr_req_t;
    signal sm_dma_wr_data : dma_wr_data_t;
    signal sm_dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;
    signal sm_done_valid  : std_logic;
    signal sm_done_wg_x   : std_logic_vector(15 downto 0);
    signal sm_done_wg_y   : std_logic_vector(15 downto 0);
    signal sm_done_wg_z   : std_logic_vector(15 downto 0);
    signal sm_fault_valid : std_logic;
    signal sm_fault_reason: std_logic_vector(31 downto 0);
    signal sm_busy        : std_logic;

    -- Instruction encoding helpers
    -- R3 format: subop[31:26] | rB[25:20] | rA[19:14] | rD[13:8] | op[7:0]
    function enc_r3(
        op : std_logic_vector(7 downto 0);
        rd : natural; ra : natural; rb : natural
    ) return std_logic_vector is
        variable v : std_logic_vector(31 downto 0) := (others => '0');
    begin
        v(7 downto 0)   := op;
        v(13 downto 8)  := std_logic_vector(to_unsigned(rd, 6));
        v(19 downto 14) := std_logic_vector(to_unsigned(ra, 6));
        v(25 downto 20) := std_logic_vector(to_unsigned(rb, 6));
        return v;
    end function;

    -- Imm format: imm12[31:20] | rA[19:14] | rD[13:8] | op[7:0]
    function enc_imm(
        op : std_logic_vector(7 downto 0);
        rd : natural; ra : natural; imm : natural
    ) return std_logic_vector is
        variable v : std_logic_vector(31 downto 0) := (others => '0');
    begin
        v(7 downto 0)   := op;
        v(13 downto 8)  := std_logic_vector(to_unsigned(rd, 6));
        v(19 downto 14) := std_logic_vector(to_unsigned(ra, 6));
        v(31 downto 20) := std_logic_vector(to_unsigned(imm, 12));
        return v;
    end function;

    -- CMP format: cond[31:26] | rB[25:20] | rA[19:14] | pD[13:8] | ISA_CMP[7:0]
    function enc_cmp(
        cond : std_logic_vector(5 downto 0);
        pd : natural; ra : natural; rb : natural
    ) return std_logic_vector is
        variable v : std_logic_vector(31 downto 0) := (others => '0');
    begin
        v(7 downto 0)   := ISA_CMP;
        v(13 downto 8)  := std_logic_vector(to_unsigned(pd, 6));
        v(19 downto 14) := std_logic_vector(to_unsigned(ra, 6));
        v(25 downto 20) := std_logic_vector(to_unsigned(rb, 6));
        v(31 downto 26) := cond;
        return v;
    end function;

    -- Control format: op[7:0] only
    function enc_ctrl(
        op : std_logic_vector(7 downto 0)
    ) return std_logic_vector is
        variable v : std_logic_vector(31 downto 0) := (others => '0');
    begin
        v(7 downto 0) := op;
        return v;
    end function;

    type mem_t is array (0 to 16383) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
        procedure wr32(addr : natural; val : std_logic_vector(31 downto 0)) is
        begin
            m(addr + 0) := val(7 downto 0);
            m(addr + 1) := val(15 downto 8);
            m(addr + 2) := val(23 downto 16);
            m(addr + 3) := val(31 downto 24);
        end procedure;
    begin
        -- DISPATCH command (9 DWs = 36 bytes)
        wr32(0,  x"00" & x"09" & ENGINE_GFXC & OPC_DISPATCH);
        wr32(4,  x"00002000");  -- kernel_addr_lo
        wr32(8,  x"00000000");  -- kernel_addr_hi
        wr32(12, x"00000000");  -- param_addr_lo
        wr32(16, x"00000000");  -- param_addr_hi
        wr32(20, x"00000000");  -- desc_root
        wr32(24, x"00010010");  -- grid_y=1, grid_x=16
        wr32(28, x"00100001");  -- group_x=16, grid_z=1
        wr32(32, x"00010001");  -- group_z=1, group_y=1

        -- Kernel object header at 0x2000
        wr32(16#2000#, KOBJ_MAGIC);
        wr32(16#2004#, x"0000" & KOBJ_ISA_VER);
        wr32(16#2008#, x"00000100");  -- code_size=256
        wr32(16#200C#, x"00000000");
        wr32(16#2010#, x"00000008");  -- max_regs=8
        wr32(16#2014#, x"00000100");  -- shared_bytes=256
        wr32(16#2018#, x"00000020");  -- entry_pc=0x20
        wr32(16#201C#, x"00000000");

        -- Kernel code at 0x2020 (16 instructions)
        wr32(16#2020#, enc_imm(ISA_SREG, 0, SREG_LANE_ID, 0));
        wr32(16#2024#, enc_imm(ISA_SHLI, 4, 0, 2));          -- r4 = lane_id * 4
        wr32(16#2028#, enc_r3(ISA_SUB,   1, 0, 0));          -- r1 = 0
        wr32(16#202C#, enc_cmp(CMP_EQ,   0, 0, 1));          -- p0 = (r0 == r1)
        wr32(16#2030#, enc_cmp(CMP_NE,   1, 0, 1));          -- p1 = (r0 != r1)
        wr32(16#2034#, enc_r3(ISA_PAND,  2, 0, 1));          -- p2 = p0 & p1
        wr32(16#2038#, enc_r3(ISA_POR,   2, 0, 1));          -- p2 = p0 | p1
        wr32(16#203C#, enc_r3(ISA_PXOR,  2, 0, 1));          -- p2 = p0 ^ p1
        wr32(16#2040#, enc_r3(ISA_PNOT,  2, 0, 0));          -- p2 = !p0
        wr32(16#2044#, enc_r3(ISA_PMOV,  3, 0, 0));          -- p3 = p0
        wr32(16#2048#, enc_imm(ISA_STSW, 0, 4, 0));          -- STSW [r4], r0
        wr32(16#204C#, enc_imm(ISA_LDSW, 2, 4, 0));          -- LDSW r2, [r4]
        wr32(16#2050#, enc_ctrl(ISA_BAR_WG));
        wr32(16#2054#, enc_ctrl(ISA_FENCE_WG));
        wr32(16#2058#, enc_ctrl(ISA_FENCE_DEV));
        wr32(16#205C#, enc_ctrl(ISA_RET));

        return m;
    end function;

    signal mem : mem_t := init_mem;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 200 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    u_cs : entity work.cmd_streamer
        generic map (ENGINE_ID => ENGINE_GFXC)
        port map (
            clk => clk, rst => rst,
            queue_valid => queue_valid, queue_qid => queue_qid,
            queue_ring_base => queue_ring_base, queue_ring_size => queue_ring_size,
            queue_rptr => queue_rptr, queue_wptr => queue_wptr,
            queue_accept => queue_accept, queue_release => queue_release,
            queue_new_rptr => queue_new_rptr,
            dma_rd_req => cs_dma_rd_req, dma_rd_resp => cs_dma_rd_resp,
            cmd_valid => cs_cmd_valid, cmd_header => cs_cmd_header,
            cmd_data => cs_cmd_data, cmd_ready => cs_cmd_ready
        );

    u_cf : entity work.compute_frontend
        port map (
            clk => clk, rst => rst,
            cmd_valid => cf_cmd_valid, cmd_header => cs_cmd_header,
            cmd_data => cs_cmd_data, cmd_ready => cf_cmd_ready,
            dma_rd_req => cf_dma_rd_req, dma_rd_resp => cf_dma_rd_resp,
            wg_valid => cf_wg_valid, wg_desc => cf_wg_desc, wg_ready => cf_wg_ready,
            fault_valid => cf_fault_valid, fault_reason => cf_fault_reason, busy => cf_busy
        );

    u_sm : entity work.sm_cluster
        port map (
            clk => clk, rst => rst,
            wg_valid => cf_wg_valid, wg_desc => cf_wg_desc, wg_ready => cf_wg_ready,
            dma_rd_req => sm_dma_rd_req, dma_rd_resp => sm_dma_rd_resp,
            dma_wr_req => sm_dma_wr_req, dma_wr_data => sm_dma_wr_data,
            dma_wr_resp => sm_dma_wr_resp,
            done_valid => sm_done_valid,
            done_wg_id_x => sm_done_wg_x, done_wg_id_y => sm_done_wg_y,
            done_wg_id_z => sm_done_wg_z,
            fault_valid => sm_fault_valid, fault_reason => sm_fault_reason, busy => sm_busy
        );

    cf_cmd_valid <= cs_cmd_valid when cs_cmd_header.opcode = OPC_DISPATCH else '0';
    cs_cmd_ready <= cf_cmd_ready when cs_cmd_header.opcode = OPC_DISPATCH else '1';

    cs_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            cs_dma_rd_resp.ready      <= '0';
            cs_dma_rd_resp.data_valid <= '0';
            cs_dma_rd_resp.data_last  <= '0';
            if cs_dma_rd_req.valid = '1' then
                cs_dma_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(cs_dma_rd_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 16384 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                cs_dma_rd_resp.data       <= beat;
                cs_dma_rd_resp.data_valid <= '1';
                cs_dma_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    cf_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            cf_dma_rd_resp.ready      <= '0';
            cf_dma_rd_resp.data_valid <= '0';
            cf_dma_rd_resp.data_last  <= '0';
            if cf_dma_rd_req.valid = '1' then
                cf_dma_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(cf_dma_rd_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 16384 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                cf_dma_rd_resp.data       <= beat;
                cf_dma_rd_resp.data_valid <= '1';
                cf_dma_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    sm_rd_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            sm_dma_rd_resp.ready      <= '0';
            sm_dma_rd_resp.data_valid <= '0';
            sm_dma_rd_resp.data_last  <= '0';
            if sm_dma_rd_req.valid = '1' then
                sm_dma_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(sm_dma_rd_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 16384 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                sm_dma_rd_resp.data       <= beat;
                sm_dma_rd_resp.data_valid <= '1';
                sm_dma_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    mem_wr : process(clk)
        variable wr_addr_lat : natural := 0;
        variable bresp_pending : boolean := false;
    begin
        if rising_edge(clk) then
            sm_dma_wr_resp.req_ready   <= '0';
            sm_dma_wr_resp.data_ready  <= '0';
            sm_dma_wr_resp.bresp_valid <= '0';

            if bresp_pending then
                sm_dma_wr_resp.bresp_valid <= '1';
                bresp_pending := false;
            end if;

            if sm_dma_wr_req.valid = '1' and sm_dma_wr_resp.req_ready = '0' then
                sm_dma_wr_resp.req_ready <= '1';
                wr_addr_lat := to_integer(unsigned(sm_dma_wr_req.addr(13 downto 0)));
            end if;

            if sm_dma_wr_data.valid = '1' and sm_dma_wr_resp.data_ready = '0' and
               sm_dma_wr_resp.req_ready = '0' then
                for i in 0 to 15 loop
                    if sm_dma_wr_data.strb(i) = '1' and (wr_addr_lat + i) < 16384 then
                        mem(wr_addr_lat + i) <= sm_dma_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                sm_dma_wr_resp.data_ready <= '1';
                bresp_pending := true;
            end if;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;
        variable done_seen    : boolean;
        variable release_seen : boolean;
        variable fault_seen   : boolean;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        report "Test: E2E pred/shared (PAND,POR,PXOR,PNOT,PMOV,LDSW,STSW,BAR,FENCE)";

        queue_valid     <= '1';
        queue_qid       <= "00000";
        queue_ring_base <= (others => '0');
        queue_ring_size <= x"00000100";
        queue_rptr      <= x"00000000";
        queue_wptr      <= x"00000024";
        wait until rising_edge(clk) and queue_accept = '1';
        queue_valid <= '0';

        done_seen    := false;
        release_seen := false;
        fault_seen   := false;
        for i in 1 to 10000 loop
            wait until rising_edge(clk);
            if sm_done_valid = '1' then done_seen := true; end if;
            if queue_release = '1' then release_seen := true; end if;
            if cf_fault_valid = '1' or sm_fault_valid = '1' then fault_seen := true; end if;
            if release_seen and done_seen then exit; end if;
        end loop;

        assert release_seen report "FAIL: queue not released" severity failure;
        assert done_seen report "FAIL: sm_cluster done not asserted" severity failure;
        assert not fault_seen report "FAIL: fault detected" severity failure;

        report "=== ALL GPU E2E PRED/SHARED TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
