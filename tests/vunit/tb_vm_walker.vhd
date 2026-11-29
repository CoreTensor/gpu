-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_vm_walker.vhd
-- Standard: VHDL-2008
-- Testbench for vm_walker (4-level page table walker)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_vm_walker is
end entity tb_vm_walker;

architecture sim of tb_vm_walker is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal req       : walker_req_t  := WALKER_REQ_INIT;
    signal req_ready : std_logic;
    signal resp      : walker_resp_t;

    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    -- 64KB byte-addressable memory model (page-aligned table placement)
    type mem_t is array (0 to 65535) of std_logic_vector(7 downto 0);

    ---------------------------------------------------------------------------
    -- Store a 64-bit PTE at byte address addr in memory (little-endian)
    ---------------------------------------------------------------------------
    procedure store_pte(variable m : inout mem_t;
                        addr : natural;
                        pte  : std_logic_vector(63 downto 0)) is
    begin
        for i in 0 to 7 loop
            m(addr + i) := pte(i*8+7 downto i*8);
        end loop;
    end procedure;

    ---------------------------------------------------------------------------
    -- Build a raw PTE value from ppn and permission bits.
    -- PTE layout: [51:12]=ppn, [5]=global, [4]=exec, [3]=uncached,
    --             [2]=user, [1]=write, [0]=present
    ---------------------------------------------------------------------------
    function make_pte(ppn     : natural;
                      present : std_logic := '1';
                      wr      : std_logic := '0';
                      exec    : std_logic := '0') return std_logic_vector is
        variable v : std_logic_vector(63 downto 0) := (others => '0');
    begin
        v(51 downto 12) := std_logic_vector(to_unsigned(ppn, 40));
        v(0) := present;
        v(1) := wr;
        v(4) := exec;
        return v;
    end function;

    ---------------------------------------------------------------------------
    -- Pre-load page tables into memory (avoids dual-driver issue).
    --
    -- Page table layout:
    --   L4 table at PA 0x0000  (page 0)
    --   L3 table at PA 0x1000  (page 1)
    --   L2 table at PA 0x2000  (page 2)
    --   L1 table at PA 0x3000  (page 3)
    --
    -- Mappings (all share L4[0]->L3[0]->L2[0]->L1[index]):
    --
    --   VA 0x0000_0000_0000_1ABC -> PA 0x0000_0000_000A_0ABC
    --     L1[1]: ppn=0xA0, present+write+exec
    --
    --   VA 0x0000_0000_0000_2ABC -> PA 0x0000_0000_000B_0ABC
    --     L1[2]: ppn=0xB0, present only (no write, no exec)
    --
    --   VA 0x0000_0000_0000_3ABC -> PA 0x0000_0000_000C_0ABC
    --     L1[3]: ppn=0xC0, present+write (no exec)
    --
    --   L4[1] at PA 0x0008: not present (zero) -- for fault test
    ---------------------------------------------------------------------------
    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -- L4[0] at byte 0x0000: present, ppn=1 -> L3 at PA 0x1000
        store_pte(m, 16#0000#, make_pte(ppn => 1, present => '1'));

        -- L3[0] at byte 0x1000: present, ppn=2 -> L2 at PA 0x2000
        store_pte(m, 16#1000#, make_pte(ppn => 2, present => '1'));

        -- L2[0] at byte 0x2000: present, ppn=3 -> L1 at PA 0x3000
        store_pte(m, 16#2000#, make_pte(ppn => 3, present => '1'));

        -- L1[1] at byte 0x3008: ppn=0xA0, present+write+exec
        store_pte(m, 16#3008#, make_pte(ppn => 16#A0#,
                  present => '1', wr => '1', exec => '1'));

        -- L1[2] at byte 0x3010: ppn=0xB0, present only (read-only, no exec)
        store_pte(m, 16#3010#, make_pte(ppn => 16#B0#, present => '1'));

        -- L1[3] at byte 0x3018: ppn=0xC0, present+write, no exec
        store_pte(m, 16#3018#, make_pte(ppn => 16#C0#,
                  present => '1', wr => '1'));

        -- L4[1] at byte 0x0008: all zeros (not present) -- no init needed
        return m;
    end function;

    signal mem : mem_t := init_mem;

    signal inject_rd_error : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.vm_walker
        port map (
            clk         => clk,
            rst         => rst,
            req         => req,
            req_ready   => req_ready,
            resp        => resp,
            dma_rd_req  => dma_rd_req,
            dma_rd_resp => dma_rd_resp
        );

    ---------------------------------------------------------------------------
    -- DMA read responder: returns 16-byte aligned data from mem.
    -- The walker sends the exact PTE byte address; a real AXI bus would
    -- return the naturally-aligned 16-byte word.  We align to a 16-byte
    -- boundary here so that the walker's addr_bit3 selection works correctly.
    ---------------------------------------------------------------------------
    rd_resp : process(clk)
        variable addr_v : natural;
        variable beat   : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            dma_rd_resp.ready       <= '0';
            dma_rd_resp.data_valid  <= '0';
            dma_rd_resp.data_last   <= '0';
            dma_rd_resp.rresp_error <= '0';

            if dma_rd_req.valid = '1' then
                dma_rd_resp.ready <= '1';
                if inject_rd_error = '1' then
                    dma_rd_resp.rresp_error <= '1';
                end if;
                -- 16-byte aligned base address (clear low 4 bits)
                addr_v := to_integer(unsigned(dma_rd_req.addr(15 downto 4))) * 16;
                for i in 0 to 15 loop
                    if addr_v + i < 65536 then
                        beat(i*8+7 downto i*8) := mem(addr_v + i);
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
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process

        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        procedure issue_walk(vmid    : std_logic_vector(3 downto 0);
                             va      : std_logic_vector(63 downto 0);
                             pt_root : std_logic_vector(63 downto 0);
                             acc     : std_logic_vector(1 downto 0)) is
        begin
            req.valid       <= '1';
            req.vmid        <= vmid;
            req.va          <= va;
            req.pt_root     <= pt_root;
            req.access_type <= acc;
            wait until rising_edge(clk) and req_ready = '1';
            req.valid <= '0';
        end procedure;

        procedure wait_resp(msg : string) is
        begin
            for i in 1 to 500 loop
                wait until rising_edge(clk);
                if resp.valid = '1' then
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for resp.valid)");
        end procedure;

        constant PT_ROOT : std_logic_vector(63 downto 0) := x"0000000000000000";

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: 4-level walk success
        -- VA = 0x0000_0000_0000_1ABC -> PA = 0x0000_0000_000A_0ABC
        -----------------------------------------------------------------
        report "Test 1: 4-level walk success";
        issue_walk(vmid    => x"1",
                   va      => x"0000000000001ABC",
                   pt_root => PT_ROOT,
                   acc     => ACCESS_READ);
        wait_resp("Test 1: walk response");

        check(resp.hit   = '1',              "T1: hit");
        check(resp.fault = '0',              "T1: no fault");
        check(resp.vmid  = x"1",            "T1: vmid");
        check(resp.va    = x"0000000000001ABC", "T1: va");
        check(resp.pa    = x"00000000000A0ABC", "T1: pa");

        wait_cycles(4);

        -----------------------------------------------------------------
        -- Test 2: L4 not-present fault
        -- VA with L4 index = 1 (PTE at 0x0008 is all zeros)
        -- VA = 0x0000_0080_0000_0000 has VA[47:39] = 1
        -----------------------------------------------------------------
        report "Test 2: L4 not-present fault";
        issue_walk(vmid    => x"2",
                   va      => x"0000008000000000",
                   pt_root => PT_ROOT,
                   acc     => ACCESS_READ);
        wait_resp("Test 2: walk response");

        check(resp.hit   = '0',              "T2: no hit");
        check(resp.fault = '1',              "T2: fault");
        check(resp.fault_reason = FAULT_PAGE_NOT_PRESENT,
              "T2: fault reason = PAGE_NOT_PRESENT");
        check(resp.vmid  = x"2",            "T2: vmid");

        wait_cycles(4);

        -----------------------------------------------------------------
        -- Test 3: Write permission violation
        -- VA = 0x0000_0000_0000_2ABC -> L1[2] has present but no write
        -----------------------------------------------------------------
        report "Test 3: Write permission violation";
        issue_walk(vmid    => x"3",
                   va      => x"0000000000002ABC",
                   pt_root => PT_ROOT,
                   acc     => ACCESS_WRITE);
        wait_resp("Test 3: walk response");

        check(resp.hit   = '0',              "T3: no hit");
        check(resp.fault = '1',              "T3: fault");
        check(resp.fault_reason = FAULT_PERM_VIOLATION,
              "T3: fault reason = PERM_VIOLATION");
        check(resp.vmid  = x"3",            "T3: vmid");

        wait_cycles(4);

        -----------------------------------------------------------------
        -- Test 4: Exec permission violation
        -- VA = 0x0000_0000_0000_3ABC -> L1[3] has present+write but no exec
        -----------------------------------------------------------------
        report "Test 4: Exec permission violation";
        issue_walk(vmid    => x"4",
                   va      => x"0000000000003ABC",
                   pt_root => PT_ROOT,
                   acc     => ACCESS_EXEC);
        wait_resp("Test 4: walk response");

        check(resp.hit   = '0',              "T4: no hit");
        check(resp.fault = '1',              "T4: fault");
        check(resp.fault_reason = FAULT_PERM_VIOLATION,
              "T4: fault reason = PERM_VIOLATION");
        check(resp.vmid  = x"4",            "T4: vmid");

        wait_cycles(4);

        -----------------------------------------------------------------
        -- Test 5: DMA read error at L2_DATA
        -----------------------------------------------------------------
        report "Test 5: DMA read error";
        inject_rd_error <= '1';
        issue_walk(vmid => x"5", va => x"0000000000001ABC", pt_root => PT_ROOT, acc => ACCESS_READ);
        wait_resp("Test 5: walk response");
        check(resp.fault = '1', "T5: fault on DMA error");
        check(resp.fault_reason = FAULT_DMA_READ_ERROR, "T5: fault reason = DMA_READ_ERROR");
        inject_rd_error <= '0';
        wait_cycles(4);

        -----------------------------------------------------------------
        report "=== ALL VM_WALKER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
