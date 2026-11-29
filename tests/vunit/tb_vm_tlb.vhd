-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_vm_tlb.vhd
-- Standard: VHDL-2008
-- Testbench for GPU VM Translation Lookaside Buffer

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_vm_tlb is
end entity tb_vm_tlb;

architecture sim of tb_vm_tlb is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Lookup interface
    signal req  : tlb_req_t  := TLB_REQ_INIT;
    signal resp : tlb_resp_t;

    -- Fill interface
    signal fill_valid : std_logic := '0';
    signal fill_vmid  : std_logic_vector(3 downto 0)  := (others => '0');
    signal fill_vpn   : std_logic_vector(35 downto 0) := (others => '0');
    signal fill_ppn   : std_logic_vector(39 downto 0) := (others => '0');
    signal fill_perms : std_logic_vector(4 downto 0)  := (others => '0');

    -- Invalidation interface
    signal inv_valid : std_logic := '0';
    signal inv_mode  : std_logic_vector(1 downto 0)  := (others => '0');
    signal inv_vmid  : std_logic_vector(3 downto 0)  := (others => '0');
    signal inv_va    : std_logic_vector(63 downto 0) := (others => '0');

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

    dut : entity work.vm_tlb
        port map (
            clk         => clk,
            rst         => rst,
            req         => req,
            resp        => resp,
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

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Fill a TLB entry: drive fill signals for 1 clock cycle
        procedure fill_entry(vmid  : std_logic_vector(3 downto 0);
                             vpn   : std_logic_vector(35 downto 0);
                             ppn   : std_logic_vector(39 downto 0);
                             perms : std_logic_vector(4 downto 0)) is
        begin
            fill_valid <= '1';
            fill_vmid  <= vmid;
            fill_vpn   <= vpn;
            fill_ppn   <= ppn;
            fill_perms <= perms;
            wait until rising_edge(clk);
            fill_valid <= '0';
        end procedure;

        -- Issue a TLB lookup and wait for the registered response
        procedure do_lookup(vmid  : std_logic_vector(3 downto 0);
                            va    : std_logic_vector(63 downto 0);
                            acc   : std_logic_vector(1 downto 0);
                            tag_v : std_logic_vector(7 downto 0)) is
        begin
            req.valid       <= '1';
            req.vmid        <= vmid;
            req.va          <= va;
            req.access_type <= acc;
            req.tag         <= tag_v;
            wait until rising_edge(clk);
            req <= TLB_REQ_INIT;
            -- Wait 1 cycle for registered output
            wait until rising_edge(clk);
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
        -- Test 1: Hit after fill
        -----------------------------------------------------------------
        report "Test 1: Hit after fill";
        -- vpn = x"000000001" => VA[47:12] = page 1 => VA = 0x0000_0000_0000_1xxx
        -- ppn = x"00000000A0" => PA[51:12] = 0xA0 => PA = 0x0000_0000_000A_0xxx
        -- perms = "01011" => {global=0, exec=1, uncached=0, write=1, read=1}
        fill_entry(x"1", x"000000001", x"00000000A0", "01011");
        wait_cycles(1);

        -- Lookup VA = 0x0000_0000_0000_1ABC => vpn = 0x000000001, offset = 0xABC
        -- Expected PA = x"000" & ppn & offset = x"000" & x"00000000A0" & x"ABC"
        --             = 0x0000_0000_000A_0ABC
        do_lookup(x"1", x"0000000000001ABC", ACCESS_READ, x"AA");

        check(resp.valid = '1', "T1: resp valid");
        check(resp.hit = '1',   "T1: cache hit");
        check(resp.fault = '0', "T1: no fault");
        check(resp.tag = x"AA", "T1: tag passthrough");
        check(resp.pa = x"00000000000A0ABC",
              "T1: PA = ppn & offset");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Miss detection
        -----------------------------------------------------------------
        report "Test 2: Miss detection";
        -- Lookup vpn=0x000000002 which was never filled
        do_lookup(x"1", x"0000000000002000", ACCESS_READ, x"BB");

        check(resp.valid = '1', "T2: resp valid");
        check(resp.hit = '0',   "T2: cache miss");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: FIFO eviction (fill 33 entries, first evicted)
        -----------------------------------------------------------------
        report "Test 3: FIFO eviction";
        -- First, do a global invalidate to start clean
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Fill 33 entries (NUM_ENTRIES=32), so entry 0 is overwritten by entry 32
        for idx in 0 to 32 loop
            fill_entry(x"3",
                       std_logic_vector(to_unsigned(idx + 100, 36)),
                       std_logic_vector(to_unsigned(idx + 200, 40)),
                       "00001");  -- read-only
        end loop;
        wait_cycles(1);

        -- Lookup entry 0 (vpn=100) -- should be evicted (miss)
        do_lookup(x"3",
                  x"0000" & std_logic_vector(to_unsigned(100, 36)) & x"000",
                  ACCESS_READ, x"C0");
        check(resp.valid = '1', "T3: evicted entry resp valid");
        check(resp.hit = '0',   "T3: evicted entry is a miss");

        -- Lookup entry 1 (vpn=101) -- should still be present (hit)
        do_lookup(x"3",
                  x"0000" & std_logic_vector(to_unsigned(101, 36)) & x"000",
                  ACCESS_READ, x"C1");
        check(resp.valid = '1', "T3: surviving entry resp valid");
        check(resp.hit = '1',   "T3: surviving entry is a hit");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Invalidate by VMID
        -----------------------------------------------------------------
        report "Test 4: Invalidate by VMID";
        -- Clear TLB
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Fill 2 entries with vmid=1
        fill_entry(x"1", x"000000010", x"0000000100", "00001");
        fill_entry(x"1", x"000000011", x"0000000110", "00001");
        -- Fill 1 entry with vmid=2
        fill_entry(x"2", x"000000020", x"0000000200", "00001");
        wait_cycles(1);

        -- Invalidate by vmid=1
        do_invalidate(INV_BY_VMID, x"1", x"0000000000000000");
        wait_cycles(1);

        -- Lookup vmid=1 entries -> should miss
        do_lookup(x"1",
                  x"000000000" & x"0010" & x"000",
                  ACCESS_READ, x"D0");
        check(resp.valid = '1', "T4: vmid1 entry0 resp valid");
        check(resp.hit = '0',   "T4: vmid1 entry0 invalidated (miss)");

        do_lookup(x"1",
                  x"000000000" & x"0011" & x"000",
                  ACCESS_READ, x"D1");
        check(resp.valid = '1', "T4: vmid1 entry1 resp valid");
        check(resp.hit = '0',   "T4: vmid1 entry1 invalidated (miss)");

        -- Lookup vmid=2 entry -> should still hit
        do_lookup(x"2",
                  x"000000000" & x"0020" & x"000",
                  ACCESS_READ, x"D2");
        check(resp.valid = '1', "T4: vmid2 entry resp valid");
        check(resp.hit = '1',   "T4: vmid2 entry survives (hit)");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: Invalidate by VA
        -----------------------------------------------------------------
        report "Test 5: Invalidate by VA";
        -- Clear TLB
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Fill entry: vpn=0x000000050
        fill_entry(x"5", x"000000050", x"0000000500", "00001");
        -- Fill another entry: vpn=0x000000060
        fill_entry(x"5", x"000000060", x"0000000600", "00001");
        wait_cycles(1);

        -- Invalidate by VA matching vpn=0x000000050 (VA[47:12]=vpn)
        do_invalidate(INV_BY_VA, x"0", x"0000000000050000");
        wait_cycles(1);

        -- Lookup vpn=0x000000050 -> miss
        do_lookup(x"5", x"0000000000050000", ACCESS_READ, x"E0");
        check(resp.valid = '1', "T5: invalidated entry resp valid");
        check(resp.hit = '0',   "T5: invalidated by VA (miss)");

        -- Lookup vpn=0x000000060 -> still hit
        do_lookup(x"5", x"0000000000060000", ACCESS_READ, x"E1");
        check(resp.valid = '1', "T5: other entry resp valid");
        check(resp.hit = '1',   "T5: other entry survives (hit)");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: Invalidate global
        -----------------------------------------------------------------
        report "Test 6: Invalidate global";
        -- Clear TLB
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Fill several entries
        fill_entry(x"1", x"000000070", x"0000000700", "00001");
        fill_entry(x"2", x"000000080", x"0000000800", "00001");
        fill_entry(x"3", x"000000090", x"0000000900", "00001");
        wait_cycles(1);

        -- Global invalidate
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- All lookups -> miss
        do_lookup(x"1", x"0000000000070000", ACCESS_READ, x"F0");
        check(resp.valid = '1', "T6: entry0 resp valid");
        check(resp.hit = '0',   "T6: entry0 invalidated (miss)");

        do_lookup(x"2", x"0000000000080000", ACCESS_READ, x"F1");
        check(resp.valid = '1', "T6: entry1 resp valid");
        check(resp.hit = '0',   "T6: entry1 invalidated (miss)");

        do_lookup(x"3", x"0000000000090000", ACCESS_READ, x"F2");
        check(resp.valid = '1', "T6: entry2 resp valid");
        check(resp.hit = '0',   "T6: entry2 invalidated (miss)");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: VMID isolation (same VPN, different VMID -> different PPN)
        -----------------------------------------------------------------
        report "Test 7: VMID isolation";
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- Fill same vpn=0x0000000A0 with vmid=1 -> ppn_1 = 0x0000000111
        fill_entry(x"1", x"0000000A0", x"0000000111", "01011");
        -- Fill same vpn=0x0000000A0 with vmid=2 -> ppn_2 = 0x0000000222
        fill_entry(x"2", x"0000000A0", x"0000000222", "01011");
        wait_cycles(1);

        -- Lookup vmid=1 -> should get ppn_1
        do_lookup(x"1", x"00000000000A0ABC", ACCESS_READ, x"71");
        check(resp.valid = '1', "T7: vmid1 resp valid");
        check(resp.hit = '1',   "T7: vmid1 hit");
        check(resp.pa = x"0000000000111ABC",
              "T7: vmid1 maps to ppn_1");

        -- Lookup vmid=2 -> should get ppn_2
        do_lookup(x"2", x"00000000000A0ABC", ACCESS_READ, x"72");
        check(resp.valid = '1', "T7: vmid2 resp valid");
        check(resp.hit = '1',   "T7: vmid2 hit");
        check(resp.pa = x"0000000000222ABC",
              "T7: vmid2 maps to ppn_2");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: Permission fault - write to read-only
        -----------------------------------------------------------------
        report "Test 8: Permission fault - write to RO";
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- perms = "00001" => {global=0, exec=0, uncached=0, write=0, read=1}
        fill_entry(x"4", x"0000000B0", x"0000000B00", "00001");
        wait_cycles(1);

        -- Lookup with ACCESS_WRITE -> should hit but fault
        do_lookup(x"4", x"00000000000B0000", ACCESS_WRITE, x"80");
        check(resp.valid = '1', "T8: resp valid");
        check(resp.hit = '1',   "T8: hit (entry exists)");
        check(resp.fault = '1', "T8: fault on write to RO page");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 9: Permission fault - exec on no-exec page
        -----------------------------------------------------------------
        report "Test 9: Permission fault - exec on no-exec";
        do_invalidate(INV_GLOBAL, x"0", x"0000000000000000");
        wait_cycles(1);

        -- perms = "00011" => {global=0, exec=0, uncached=0, write=1, read=1}
        fill_entry(x"4", x"0000000C0", x"0000000C00", "00011");
        wait_cycles(1);

        -- Lookup with ACCESS_EXEC -> should hit but fault
        do_lookup(x"4", x"00000000000C0000", ACCESS_EXEC, x"90");
        check(resp.valid = '1', "T9: resp valid");
        check(resp.hit = '1',   "T9: hit (entry exists)");
        check(resp.fault = '1', "T9: fault on exec to no-exec page");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL VM TLB TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
