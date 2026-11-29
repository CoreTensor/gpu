-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_vm_e2e.vhd
-- Standard: VHDL-2008
-- End-to-end testbench: TLB -> walker -> memory model.
-- Tests TLB miss -> walker walks -> fills TLB -> retry hits.
-- Then invalidate -> miss again.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_vm_e2e is
end entity tb_vm_e2e;

architecture sim of tb_vm_e2e is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- TLB interface
    signal tlb_req       : tlb_req_t  := TLB_REQ_INIT;
    signal tlb_resp      : tlb_resp_t;
    signal fill_valid    : std_logic := '0';
    signal fill_vmid     : std_logic_vector(3 downto 0)  := (others => '0');
    signal fill_vpn      : std_logic_vector(35 downto 0) := (others => '0');
    signal fill_ppn      : std_logic_vector(39 downto 0) := (others => '0');
    signal fill_perms    : std_logic_vector(4 downto 0)  := (others => '0');
    signal inv_valid     : std_logic := '0';
    signal inv_mode      : std_logic_vector(1 downto 0)  := (others => '0');
    signal inv_vmid      : std_logic_vector(3 downto 0)  := (others => '0');
    signal inv_va        : std_logic_vector(63 downto 0) := (others => '0');

    -- Walker interface
    signal walker_req       : walker_req_t  := WALKER_REQ_INIT;
    signal walker_req_ready : std_logic;
    signal walker_resp      : walker_resp_t;
    signal dma_rd_req       : dma_rd_req_t;
    signal dma_rd_resp      : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- Coordination between stim and miss handler
    signal miss_pending : std_logic := '0';
    signal fill_done    : std_logic := '0';
    signal walk_fault   : std_logic := '0';

    -- Stim stores the VA/vmid/access for the miss handler
    signal miss_va          : std_logic_vector(63 downto 0) := (others => '0');
    signal miss_vmid        : std_logic_vector(3 downto 0)  := (others => '0');
    signal miss_access_type : std_logic_vector(1 downto 0)  := (others => '0');

    -- Hardwired page table root (PA of L4 table)
    constant PT_ROOT : std_logic_vector(63 downto 0) := x"0000000000000000";

    ---------------------------------------------------------------------------
    -- Memory model (64KB) pre-loaded with page tables
    ---------------------------------------------------------------------------
    type mem_t is array (0 to 65535) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m   : mem_t := (others => (others => '0'));
        variable pte : std_logic_vector(63 downto 0);
    begin
        -- L4 table at PA 0x0000
        -- L4[0] -> L3 at PA 0x1000: ppn = 0x1000 >> 12 = 1, present
        -- PTE = (1 << 12) | 1 = 0x0000_0000_0000_1001
        pte := x"0000000000001001";
        for i in 0 to 7 loop
            m(16#0000# + i) := pte(i*8+7 downto i*8);
        end loop;

        -- L3 table at PA 0x1000
        -- L3[0] -> L2 at PA 0x2000: ppn = 2, present
        -- PTE = (2 << 12) | 1 = 0x0000_0000_0000_2001
        pte := x"0000000000002001";
        for i in 0 to 7 loop
            m(16#1000# + i) := pte(i*8+7 downto i*8);
        end loop;

        -- L2 table at PA 0x2000
        -- L2[0] -> L1 at PA 0x3000: ppn = 3, present
        -- PTE = (3 << 12) | 1 = 0x0000_0000_0000_3001
        pte := x"0000000000003001";
        for i in 0 to 7 loop
            m(16#2000# + i) := pte(i*8+7 downto i*8);
        end loop;

        -- L1 table at PA 0x3000
        -- L1[1] at offset 0x3008: ppn=0xA0, present+write+exec
        -- PTE bits: [0]=present=1, [1]=write=1, [4]=exec=1 => 0x13
        -- ppn in [51:12] = 0xA0 => (0xA0 << 12) = 0xA0000
        -- PTE = 0x0000_0000_000A_0013
        pte := x"00000000000A0013";
        for i in 0 to 7 loop
            m(16#3008# + i) := pte(i*8+7 downto i*8);
        end loop;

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
        wait for 100 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    ---------------------------------------------------------------------------
    -- DUT: TLB
    ---------------------------------------------------------------------------
    u_tlb : entity work.vm_tlb
        generic map (
            NUM_ENTRIES => 32
        )
        port map (
            clk         => clk,
            rst         => rst,
            req         => tlb_req,
            resp        => tlb_resp,
            fill_valid  => fill_valid,
            fill_vmid   => fill_vmid,
            fill_vpn    => fill_vpn,
            fill_ppn    => fill_ppn,
            fill_perms  => fill_perms,
            inv_valid   => inv_valid,
            inv_mode    => inv_mode,
            inv_vmid    => inv_vmid,
            inv_va      => inv_va
        );

    ---------------------------------------------------------------------------
    -- DUT: Walker
    ---------------------------------------------------------------------------
    u_walker : entity work.vm_walker
        port map (
            clk         => clk,
            rst         => rst,
            req         => walker_req,
            req_ready   => walker_req_ready,
            resp        => walker_resp,
            dma_rd_req  => dma_rd_req,
            dma_rd_resp => dma_rd_resp
        );

    ---------------------------------------------------------------------------
    -- DMA read responder: serves walker PTE reads from memory model.
    -- Returns 16 bytes from the 16-byte-aligned base address so that
    -- the walker can select the correct 64-bit half via addr bit 3.
    ---------------------------------------------------------------------------
    rd_resp_p : process(clk)
        variable base_addr : natural;
        variable beat      : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            dma_rd_resp.ready      <= '0';
            dma_rd_resp.data_valid <= '0';
            dma_rd_resp.data_last  <= '0';
            dma_rd_resp.rresp_error <= '0';

            if dma_rd_req.valid = '1' then
                dma_rd_resp.ready <= '1';
                -- Align to 16-byte boundary for 128-bit bus
                base_addr := to_integer(unsigned(dma_rd_req.addr(15 downto 4))) * 16;
                for i in 0 to 15 loop
                    if base_addr + i < 65536 then
                        beat(i*8+7 downto i*8) := mem(base_addr + i);
                    else
                        beat(i*8+7 downto i*8) := x"00";
                    end if;
                end loop;
                dma_rd_resp.data       <= beat;
                dma_rd_resp.data_valid <= '1';
                dma_rd_resp.data_last  <= '1';
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Miss handler: bridges TLB misses to the walker and fills results back.
    -- Waits for miss_pending from stim, issues walker request, waits for
    -- walker response, fills TLB on hit, signals fill_done or walk_fault.
    ---------------------------------------------------------------------------
    miss_handler_p : process(clk)
        type mh_state_t is (MH_IDLE, MH_WALK_REQ, MH_WALK_WAIT, MH_FILL, MH_FAULT);
        variable state : mh_state_t := MH_IDLE;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          := MH_IDLE;
                walker_req     <= WALKER_REQ_INIT;
                fill_valid     <= '0';
                fill_vmid      <= (others => '0');
                fill_vpn       <= (others => '0');
                fill_ppn       <= (others => '0');
                fill_perms     <= (others => '0');
                fill_done      <= '0';
                walk_fault     <= '0';
            else
                -- Defaults: clear one-shot outputs
                fill_valid <= '0';
                fill_done  <= '0';
                walk_fault <= '0';

                case state is
                    when MH_IDLE =>
                        walker_req.valid <= '0';
                        if miss_pending = '1' then
                            state := MH_WALK_REQ;
                        end if;

                    when MH_WALK_REQ =>
                        walker_req.valid       <= '1';
                        walker_req.vmid        <= miss_vmid;
                        walker_req.va          <= miss_va;
                        walker_req.pt_root     <= PT_ROOT;
                        walker_req.access_type <= miss_access_type;
                        -- Only complete handshake when valid has been
                        -- registered for at least one cycle (per memory
                        -- notes: never set valid='1' then override '0'
                        -- in same delta).
                        if walker_req.valid = '1' and walker_req_ready = '1' then
                            walker_req.valid <= '0';
                            state := MH_WALK_WAIT;
                        end if;

                    when MH_WALK_WAIT =>
                        walker_req.valid <= '0';
                        if walker_resp.valid = '1' then
                            if walker_resp.hit = '1' and walker_resp.fault = '0' then
                                -- Walk succeeded: fill TLB
                                state := MH_FILL;
                            else
                                -- Walk faulted
                                state := MH_FAULT;
                            end if;
                        end if;

                    when MH_FILL =>
                        fill_valid <= '1';
                        fill_vmid  <= miss_vmid;
                        fill_vpn   <= miss_va(47 downto 12);
                        fill_ppn   <= walker_resp.pa(51 downto 12);
                        -- PTE had present+write+exec => perms = {global=0, exec=1, uncached=0, write=1, read=1}
                        fill_perms <= "01011";
                        fill_done  <= '1';
                        state := MH_IDLE;

                    when MH_FAULT =>
                        walk_fault <= '1';
                        state := MH_IDLE;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus process
    ---------------------------------------------------------------------------
    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Issue a TLB lookup and wait for the registered response
        procedure do_lookup(vmid  : std_logic_vector(3 downto 0);
                            va    : std_logic_vector(63 downto 0);
                            acc   : std_logic_vector(1 downto 0);
                            tag_v : std_logic_vector(7 downto 0)) is
        begin
            tlb_req.valid       <= '1';
            tlb_req.vmid        <= vmid;
            tlb_req.va          <= va;
            tlb_req.access_type <= acc;
            tlb_req.tag         <= tag_v;
            wait until rising_edge(clk);
            tlb_req <= TLB_REQ_INIT;
            -- Wait 1 cycle for registered output
            wait until rising_edge(clk);
        end procedure;

        -- Trigger a miss handler walk for the given VA, then wait for completion
        procedure trigger_walk(vmid : std_logic_vector(3 downto 0);
                               va   : std_logic_vector(63 downto 0);
                               acc  : std_logic_vector(1 downto 0)) is
        begin
            miss_vmid        <= vmid;
            miss_va          <= va;
            miss_access_type <= acc;
            miss_pending     <= '1';
            wait until rising_edge(clk);
            -- Wait for miss handler to latch the request
            wait until rising_edge(clk);
            miss_pending <= '0';
            -- Wait for fill_done or walk_fault
            for i in 1 to 500 loop
                wait until rising_edge(clk);
                if fill_done = '1' or walk_fault = '1' then
                    return;
                end if;
            end loop;
            check(false, "trigger_walk timeout");
        end procedure;

        -- Invalidate TLB entries
        procedure do_invalidate(mode : std_logic_vector(1 downto 0);
                                vmid : std_logic_vector(3 downto 0);
                                va   : std_logic_vector(63 downto 0)) is
        begin
            inv_valid <= '1';
            inv_mode  <= mode;
            inv_vmid  <= vmid;
            inv_va    <= va;
            wait until rising_edge(clk);
            inv_valid <= '0';
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: TLB miss -> walker walks -> fill -> retry hit
        -----------------------------------------------------------------
        report "Test 1: TLB miss -> walker walk -> fill -> retry hit";

        -- Step 1a: Issue TLB lookup - expect miss (TLB is empty)
        do_lookup(x"1", x"0000000000001ABC", ACCESS_READ, x"01");
        check(tlb_resp.valid = '1', "T1a: resp valid");
        check(tlb_resp.hit = '0',   "T1a: TLB miss (empty)");

        -- Step 1b: Trigger walker via miss handler
        trigger_walk(x"1", x"0000000000001ABC", ACCESS_READ);
        check(walk_fault = '0', "T1b: walker did not fault");

        -- Wait for fill to propagate
        wait_cycles(2);

        -- Step 1c: Re-issue same TLB lookup - expect hit
        do_lookup(x"1", x"0000000000001ABC", ACCESS_READ, x"02");
        check(tlb_resp.valid = '1', "T1c: resp valid");
        check(tlb_resp.hit = '1',   "T1c: TLB hit after fill");
        check(tlb_resp.fault = '0', "T1c: no fault");
        check(tlb_resp.pa = x"00000000000A0ABC",
              "T1c: PA = ppn(0xA0) << 12 | offset(0xABC)");
        check(tlb_resp.tag = x"02", "T1c: tag passthrough");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Invalidate global -> miss again
        -----------------------------------------------------------------
        report "Test 2: Invalidate global -> miss again";

        -- Invalidate all TLB entries
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Re-issue same lookup - should miss
        do_lookup(x"1", x"0000000000001ABC", ACCESS_READ, x"03");
        check(tlb_resp.valid = '1', "T2: resp valid");
        check(tlb_resp.hit = '0',   "T2: TLB miss after global invalidate");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL VM E2E TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
