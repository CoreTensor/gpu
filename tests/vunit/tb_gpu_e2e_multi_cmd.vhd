-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_e2e_multi_cmd.vhd
-- Standard: VHDL-2008
-- E2E test: cmd_streamer fetches DISPATCH + SIGNAL_FENCE from ring buffer,
-- routes DISPATCH to compute_frontend/sm_cluster and SIGNAL_FENCE to fence_unit.
-- Verifies kernel execution + fence write + IRQ in multi-command sequence.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gpu_e2e_multi_cmd is
end entity tb_gpu_e2e_multi_cmd;

architecture sim of tb_gpu_e2e_multi_cmd is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Queue grant to cmd_streamer
    signal queue_valid     : std_logic := '0';
    signal queue_qid       : std_logic_vector(4 downto 0) := (others => '0');
    signal queue_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal queue_ring_size : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_rptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_wptr      : std_logic_vector(31 downto 0) := (others => '0');
    signal queue_accept    : std_logic;
    signal queue_release   : std_logic;
    signal queue_new_rptr  : std_logic_vector(31 downto 0);

    -- cmd_streamer DMA (reads ring buffer)
    signal cs_dma_rd_req  : dma_rd_req_t;
    signal cs_dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- cmd_streamer command output
    signal cs_cmd_valid  : std_logic;
    signal cs_cmd_header : cmd_header_t;
    signal cs_cmd_data   : std_logic_vector(255 downto 0);
    signal cs_cmd_ready  : std_logic;

    -- compute_frontend signals
    signal cf_cmd_valid   : std_logic;
    signal cf_cmd_ready   : std_logic;
    signal cf_dma_rd_req  : dma_rd_req_t;
    signal cf_dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal cf_wg_valid    : std_logic;
    signal cf_wg_desc     : workgroup_desc_t;
    signal cf_wg_ready    : std_logic;
    signal cf_fault_valid : std_logic;
    signal cf_fault_reason: std_logic_vector(31 downto 0);
    signal cf_busy        : std_logic;

    -- sm_cluster signals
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

    -- fence_unit signals
    signal fu_wr_req    : dma_wr_req_t;
    signal fu_wr_data   : dma_wr_data_t;
    signal fu_wr_resp   : dma_wr_resp_t := DMA_WR_RESP_INIT;
    signal fu_rd_req    : dma_rd_req_t;
    signal fu_rd_resp   : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal fu_cmd_valid : std_logic;
    signal fu_cmd_ready : std_logic;
    signal irq_fence    : std_logic;
    signal fu_fault_valid  : std_logic;
    signal fu_fault_va     : std_logic_vector(63 downto 0);
    signal fu_fault_reason : std_logic_vector(31 downto 0);

    -- Memory model (16KB)
    -- 0x0000-0x0037: Ring buffer (DISPATCH 36 bytes + SIGNAL_FENCE 20 bytes = 56 bytes)
    -- 0x0300-0x030F: Fence memory location
    -- 0x2000-0x201F: Kernel object header (32 bytes)
    -- 0x2020-0x202B: Kernel code (3 instructions)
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
        -- DISPATCH command at ring offset 0 (9 DWs = 36 bytes)
        wr32(0,  x"00" & x"09" & ENGINE_GFXC & OPC_DISPATCH);
        wr32(4,  x"00002000");  -- kernel_addr_lo
        wr32(8,  x"00000000");  -- kernel_addr_hi
        wr32(12, x"00000000");  -- param_addr_lo
        wr32(16, x"00000000");  -- param_addr_hi
        wr32(20, x"00000000");  -- desc_root
        wr32(24, x"00010010");  -- grid_y=1, grid_x=16
        wr32(28, x"00100001");  -- group_x=16, grid_z=1
        wr32(32, x"00010001");  -- group_z=1, group_y=1

        -- SIGNAL_FENCE at ring offset 36 (5 DWs = 20 bytes)
        wr32(36, x"00" & x"05" & ENGINE_GFXC & OPC_SIGNAL_FENCE);
        wr32(40, x"00000300");  -- fence_addr_lo
        wr32(44, x"00000000");  -- fence_addr_hi
        wr32(48, x"00000042");  -- value_lo = 0x42
        wr32(52, x"00000000");  -- value_hi

        -- Kernel object header at 0x2000 (32 bytes)
        wr32(16#2000#, KOBJ_MAGIC);
        wr32(16#2004#, x"0000" & KOBJ_ISA_VER);
        wr32(16#2008#, x"00000100");  -- code_size = 256
        wr32(16#200C#, x"00000000");  -- const_size
        wr32(16#2010#, x"00000008");  -- max_regs = 8
        wr32(16#2014#, x"00000000");  -- shared_bytes
        wr32(16#2018#, x"00000020");  -- entry_pc = 32
        wr32(16#201C#, x"00000000");  -- reserved

        -- Kernel code at 0x2020
        wr32(16#2020#, x"00000060");  -- SREG r0, lane_id
        wr32(16#2024#, x"06400070");  -- ADDI r0, r0, 100
        wr32(16#2028#, x"00000022");  -- RET

        return m;
    end function;

    signal mem : mem_t := init_mem;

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

    -- cmd_streamer (GFXC engine)
    u_cs : entity work.cmd_streamer
        generic map (ENGINE_ID => ENGINE_GFXC)
        port map (
            clk            => clk,
            rst            => rst,
            queue_valid    => queue_valid,
            queue_qid      => queue_qid,
            queue_ring_base=> queue_ring_base,
            queue_ring_size=> queue_ring_size,
            queue_rptr     => queue_rptr,
            queue_wptr     => queue_wptr,
            queue_accept   => queue_accept,
            queue_release  => queue_release,
            queue_new_rptr => queue_new_rptr,
            dma_rd_req     => cs_dma_rd_req,
            dma_rd_resp    => cs_dma_rd_resp,
            cmd_valid      => cs_cmd_valid,
            cmd_header     => cs_cmd_header,
            cmd_data       => cs_cmd_data,
            cmd_ready      => cs_cmd_ready
        );

    -- compute_frontend
    u_cf : entity work.compute_frontend
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => cf_cmd_valid,
            cmd_header   => cs_cmd_header,
            cmd_data     => cs_cmd_data,
            cmd_ready    => cf_cmd_ready,
            dma_rd_req   => cf_dma_rd_req,
            dma_rd_resp  => cf_dma_rd_resp,
            wg_valid     => cf_wg_valid,
            wg_desc      => cf_wg_desc,
            wg_ready     => cf_wg_ready,
            fault_valid  => cf_fault_valid,
            fault_reason => cf_fault_reason,
            busy         => cf_busy
        );

    -- sm_cluster
    u_sm : entity work.sm_cluster
        port map (
            clk          => clk,
            rst          => rst,
            wg_valid     => cf_wg_valid,
            wg_desc      => cf_wg_desc,
            wg_ready     => cf_wg_ready,
            dma_rd_req   => sm_dma_rd_req,
            dma_rd_resp  => sm_dma_rd_resp,
            dma_wr_req   => sm_dma_wr_req,
            dma_wr_data  => sm_dma_wr_data,
            dma_wr_resp  => sm_dma_wr_resp,
            done_valid   => sm_done_valid,
            done_wg_id_x => sm_done_wg_x,
            done_wg_id_y => sm_done_wg_y,
            done_wg_id_z => sm_done_wg_z,
            fault_valid  => sm_fault_valid,
            fault_reason => sm_fault_reason,
            busy         => sm_busy
        );

    -- fence_unit
    u_fu : entity work.fence_unit
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => fu_cmd_valid,
            cmd_header   => cs_cmd_header,
            cmd_data     => cs_cmd_data,
            cmd_ready    => fu_cmd_ready,
            dma_wr_req   => fu_wr_req,
            dma_wr_data  => fu_wr_data,
            dma_wr_resp  => fu_wr_resp,
            dma_rd_req   => fu_rd_req,
            dma_rd_resp  => fu_rd_resp,
            irq_fence    => irq_fence,
            fault_valid  => fu_fault_valid,
            fault_va     => fu_fault_va,
            fault_reason => fu_fault_reason
        );

    -- Combinational command routing
    cf_cmd_valid <= cs_cmd_valid when cs_cmd_header.opcode = OPC_DISPATCH
                    else '0';

    fu_cmd_valid <= cs_cmd_valid when cs_cmd_header.opcode = OPC_SIGNAL_FENCE or
                                      cs_cmd_header.opcode = OPC_WAIT_FENCE
                    else '0';

    cs_cmd_ready <= cf_cmd_ready when cs_cmd_header.opcode = OPC_DISPATCH
                    else fu_cmd_ready when cs_cmd_header.opcode = OPC_SIGNAL_FENCE or
                                           cs_cmd_header.opcode = OPC_WAIT_FENCE
                    else '1';

    -- DMA read responder for cmd_streamer (ring buffer)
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

    -- DMA read responder for compute_frontend (kernel header)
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

    -- DMA read responder for sm_cluster (instruction fetch)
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

    -- DMA read responder for fence_unit (WAIT_FENCE polling, unused here)
    fu_rd_dma : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            fu_rd_resp.ready      <= '0';
            fu_rd_resp.data_valid <= '0';
            fu_rd_resp.data_last  <= '0';
            if fu_rd_req.valid = '1' then
                fu_rd_resp.ready <= '1';
                addr_v := to_integer(unsigned(fu_rd_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if addr_v + i < 16384 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                fu_rd_resp.data       <= beat;
                fu_rd_resp.data_valid <= '1';
                fu_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    -- Unified DMA write responder: handles both sm_cluster and fence_unit writes
    mem_wr : process(clk)
        variable addr_v : natural;
    begin
        if rising_edge(clk) then
            -- sm_cluster write (kernel has no stores, but wire it up)
            sm_dma_wr_resp.req_ready   <= '0';
            sm_dma_wr_resp.data_ready  <= '0';
            sm_dma_wr_resp.bresp_valid <= '0';
            if sm_dma_wr_req.valid = '1' and sm_dma_wr_resp.req_ready = '0' then
                sm_dma_wr_resp.req_ready <= '1';
            end if;
            if sm_dma_wr_data.valid = '1' and sm_dma_wr_resp.data_ready = '0' and
               sm_dma_wr_resp.req_ready = '0' then
                addr_v := to_integer(unsigned(sm_dma_wr_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if sm_dma_wr_data.strb(i) = '1' and (addr_v + i) < 16384 then
                        mem(addr_v + i) <= sm_dma_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                sm_dma_wr_resp.data_ready  <= '1';
                sm_dma_wr_resp.bresp_valid <= '1';
            end if;

            -- fence_unit write (SIGNAL_FENCE)
            fu_wr_resp.req_ready   <= '0';
            fu_wr_resp.data_ready  <= '0';
            fu_wr_resp.bresp_valid <= '0';
            if fu_wr_req.valid = '1' and fu_wr_resp.req_ready = '0' then
                fu_wr_resp.req_ready <= '1';
            end if;
            if fu_wr_data.valid = '1' and fu_wr_resp.data_ready = '0' and
               fu_wr_resp.req_ready = '0' then
                addr_v := to_integer(unsigned(fu_wr_req.addr(13 downto 0)));
                for i in 0 to 15 loop
                    if fu_wr_data.strb(i) = '1' and (addr_v + i) < 16384 then
                        mem(addr_v + i) <= fu_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                fu_wr_resp.data_ready  <= '1';
                fu_wr_resp.bresp_valid <= '1';
            end if;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        impure function mem_read64(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(63 downto 0);
        begin
            for i in 0 to 7 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        variable done_seen    : boolean;
        variable release_seen : boolean;
        variable irq_seen     : boolean;
        variable fault_seen   : boolean;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        report "Test: E2E DISPATCH + SIGNAL_FENCE (multi-command)";

        -- Submit queue: DISPATCH(36) + SIGNAL_FENCE(20) = 56 bytes = 0x38
        queue_valid     <= '1';
        queue_qid       <= "00000";
        queue_ring_base <= (others => '0');
        queue_ring_size <= x"00000100";  -- 256 bytes
        queue_rptr      <= x"00000000";
        queue_wptr      <= x"00000038";  -- 56 bytes
        wait until rising_edge(clk) and queue_accept = '1';
        queue_valid <= '0';

        -- Wait for all events: queue_release, done_valid, irq
        -- (queue_release may pulse before done_valid, track all as booleans)
        done_seen    := false;
        release_seen := false;
        irq_seen     := false;
        fault_seen   := false;
        for i in 1 to 10000 loop
            wait until rising_edge(clk);
            if sm_done_valid = '1' then
                done_seen := true;
            end if;
            if queue_release = '1' then
                release_seen := true;
            end if;
            if irq_fence = '1' then
                irq_seen := true;
            end if;
            if cf_fault_valid = '1' or sm_fault_valid = '1' or fu_fault_valid = '1' then
                fault_seen := true;
            end if;
            if release_seen and done_seen then
                exit;
            end if;
        end loop;

        -- Verify all outcomes
        check(release_seen, "E2E multi_cmd: queue released");
        check(queue_new_rptr = x"00000038",
              "E2E multi_cmd: rptr advanced to 0x38 (56 bytes)");
        check(done_seen, "E2E multi_cmd: sm_cluster done_valid asserted");
        check(irq_seen, "E2E multi_cmd: IRQ seen from SIGNAL_FENCE");
        check(not fault_seen, "E2E multi_cmd: no faults");

        wait_cycles(2);

        -- Verify: fence value 0x42 at 0x300
        check(mem_read64(768) = x"00000000_00000042",
              "E2E multi_cmd: fence value at 0x300");

        -----------------------------------------------------------------
        report "=== ALL GPU E2E MULTI CMD TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
