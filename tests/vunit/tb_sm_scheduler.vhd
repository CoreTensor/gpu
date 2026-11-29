-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_scheduler.vhd
-- Standard: VHDL-2008
-- Testbench for GPU wave scheduler (round-robin)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_scheduler is
end entity tb_sm_scheduler;

architecture sim of tb_sm_scheduler is

    constant NUM_WAVES : positive := 4;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Wave state inputs
    signal wave_valid   : std_logic_vector(NUM_WAVES-1 downto 0) := (others => '0');
    signal wave_barrier : std_logic_vector(NUM_WAVES-1 downto 0) := (others => '0');
    signal wave_sb_zero : std_logic_vector(NUM_WAVES-1 downto 0) := (others => '1');
    signal wave_pcs     : std_logic_vector(NUM_WAVES*32-1 downto 0) := (others => '0');

    -- Issue interface
    signal issue_valid : std_logic;
    signal issue_id    : std_logic_vector(3 downto 0);
    signal issue_pc    : std_logic_vector(31 downto 0);
    signal issue_ack   : std_logic := '0';

    -- Wave completion
    signal wave_done_valid : std_logic := '0';
    signal wave_done_id    : std_logic_vector(3 downto 0) := (others => '0');

    -- Status
    signal idle : std_logic;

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

    dut : entity work.sm_scheduler
        generic map (
            NUM_WAVES => NUM_WAVES
        )
        port map (
            clk             => clk,
            rst             => rst,
            wave_valid      => wave_valid,
            wave_barrier    => wave_barrier,
            wave_sb_zero    => wave_sb_zero,
            wave_pcs        => wave_pcs,
            issue_valid     => issue_valid,
            issue_id        => issue_id,
            issue_pc        => issue_pc,
            issue_ack       => issue_ack,
            wave_done_valid => wave_done_valid,
            wave_done_id    => wave_done_id,
            idle            => idle
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Set the PC for a given wave index in the packed wave_pcs vector
        procedure set_wave_pc(idx : natural; pc : std_logic_vector(31 downto 0)) is
        begin
            wave_pcs(idx*32+31 downto idx*32) <= pc;
        end procedure;

        -- Wait for issue_valid='1', with bounded timeout
        procedure wait_issue(msg : string) is
        begin
            for i in 1 to 100 loop
                wait until rising_edge(clk);
                if issue_valid = '1' then
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for issue_valid)");
        end procedure;

        -- Captured issue results
        variable v_id : integer;
        variable v_pc : std_logic_vector(31 downto 0);

        -- Issue+ack: wait for issue_valid, capture id/pc, ack for one cycle
        procedure issue_ack_get_id(variable id_out : out integer; msg : string) is
        begin
            wait_issue(msg);
            id_out := to_integer(unsigned(issue_id));
            v_pc   := issue_pc;
            issue_ack <= '1';
            wait until rising_edge(clk);
            issue_ack <= '0';
        end procedure;

        -- Drain: clear all ready waves, ack any pending issue, wait for idle.
        -- Use between tests to leave DUT in a clean SCH_IDLE state.
        procedure drain is
        begin
            wave_valid <= "0000";
            -- Ack any pending issue the DUT may have latched
            for i in 1 to 20 loop
                wait until rising_edge(clk);
                if issue_valid = '1' then
                    issue_ack <= '1';
                    wait until rising_edge(clk);
                    issue_ack <= '0';
                end if;
                if idle = '1' and issue_valid = '0' then
                    exit;
                end if;
            end loop;
            wait_cycles(1);
        end procedure;

        -- Apply a synchronous reset, bringing DUT to known state with
        -- last_issued=0 and state=SCH_IDLE.
        procedure do_reset is
        begin
            rst <= '1';
            wait_cycles(2);
            rst <= '0';
            wait_cycles(2);
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Single ready wave issues it
        -----------------------------------------------------------------
        report "Test 1: Single ready wave issues it";
        wave_valid   <= "0001";
        wave_barrier <= "0000";
        wave_sb_zero <= "1111";
        set_wave_pc(0, x"00001000");
        set_wave_pc(1, x"00000000");
        set_wave_pc(2, x"00000000");
        set_wave_pc(3, x"00000000");

        -- Wait for scheduler to find the wave and issue it
        wait_issue("Test1: wave 0 issue");
        check(issue_id = x"0", "Test1: issue_id = 0");
        check(issue_pc = x"00001000", "Test1: issue_pc = 0x1000");

        -- Ack it
        issue_ack <= '1';
        wait until rising_edge(clk);
        issue_ack <= '0';

        -- Clean up: drain any re-issued waves, then reset for test 2
        drain;
        do_reset;

        -----------------------------------------------------------------
        -- Test 2: 4 waves ready, round-robin
        -----------------------------------------------------------------
        report "Test 2: 4 waves ready, round-robin";
        wave_valid   <= "1111";
        wave_barrier <= "0000";
        wave_sb_zero <= "1111";
        set_wave_pc(0, x"00001000");
        set_wave_pc(1, x"00002000");
        set_wave_pc(2, x"00003000");
        set_wave_pc(3, x"00004000");

        -- After reset, last_issued=0. Round-robin starts at 0+1=1.
        -- Expected order: 1, 2, 3, 0
        issue_ack_get_id(v_id, "Test2 issue 1");
        check(v_id = 1, "Test2: first issue = wave 1, got " & integer'image(v_id));
        check(v_pc = x"00002000", "Test2: first PC = 0x2000");

        issue_ack_get_id(v_id, "Test2 issue 2");
        check(v_id = 2, "Test2: second issue = wave 2, got " & integer'image(v_id));
        check(v_pc = x"00003000", "Test2: second PC = 0x3000");

        issue_ack_get_id(v_id, "Test2 issue 3");
        check(v_id = 3, "Test2: third issue = wave 3, got " & integer'image(v_id));
        check(v_pc = x"00004000", "Test2: third PC = 0x4000");

        issue_ack_get_id(v_id, "Test2 issue 4");
        check(v_id = 0, "Test2: fourth issue = wave 0, got " & integer'image(v_id));
        check(v_pc = x"00001000", "Test2: fourth PC = 0x1000");

        -- Second round: should wrap back around: 1, 2, 3, 0
        issue_ack_get_id(v_id, "Test2 issue 5");
        check(v_id = 1, "Test2: fifth issue = wave 1 (wrap), got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test2 issue 6");
        check(v_id = 2, "Test2: sixth issue = wave 2 (wrap), got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test2 issue 7");
        check(v_id = 3, "Test2: seventh issue = wave 3 (wrap), got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test2 issue 8");
        check(v_id = 0, "Test2: eighth issue = wave 0 (wrap), got " & integer'image(v_id));

        -- Clean up
        drain;
        do_reset;

        -----------------------------------------------------------------
        -- Test 3: Barrier-blocked wave skipped
        -----------------------------------------------------------------
        report "Test 3: Barrier-blocked wave skipped";
        wave_valid   <= "1111";
        wave_barrier <= "0010";  -- wave 1 blocked by barrier
        wave_sb_zero <= "1111";
        set_wave_pc(0, x"00001000");
        set_wave_pc(1, x"00002000");
        set_wave_pc(2, x"00003000");
        set_wave_pc(3, x"00004000");

        -- After reset, last_issued=0. Round-robin from 1.
        -- Wave 1 blocked. Order: 2, 3, 0, 2, ...
        issue_ack_get_id(v_id, "Test3 issue 1");
        check(v_id = 2, "Test3: first issue = wave 2 (skip 1), got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test3 issue 2");
        check(v_id = 3, "Test3: second issue = wave 3, got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test3 issue 3");
        check(v_id = 0, "Test3: third issue = wave 0, got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test3 issue 4");
        check(v_id = 2, "Test3: fourth issue = wave 2 (wrap, skip 1), got " & integer'image(v_id));

        -- Clean up
        drain;
        do_reset;

        -----------------------------------------------------------------
        -- Test 4: Scoreboard-stalled wave skipped
        -----------------------------------------------------------------
        report "Test 4: Scoreboard-stalled wave skipped";
        wave_valid   <= "1111";
        wave_barrier <= "0000";
        wave_sb_zero <= "1101";  -- wave 1 stalled (sb_zero='0')
        set_wave_pc(0, x"00001000");
        set_wave_pc(1, x"00002000");
        set_wave_pc(2, x"00003000");
        set_wave_pc(3, x"00004000");

        -- After reset, last_issued=0. Round-robin from 1.
        -- Wave 1 stalled. Order: 2, 3, 0, 2, ...
        issue_ack_get_id(v_id, "Test4 issue 1");
        check(v_id = 2, "Test4: first issue = wave 2 (skip 1), got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test4 issue 2");
        check(v_id = 3, "Test4: second issue = wave 3, got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test4 issue 3");
        check(v_id = 0, "Test4: third issue = wave 0, got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test4 issue 4");
        check(v_id = 2, "Test4: fourth issue = wave 2 (wrap, skip 1), got " & integer'image(v_id));

        -- Clean up
        drain;
        do_reset;

        -----------------------------------------------------------------
        -- Test 5: No ready waves -> idle
        -----------------------------------------------------------------
        report "Test 5: No ready waves -> idle";
        wave_valid   <= "0000";
        wave_barrier <= "0000";
        wave_sb_zero <= "1111";
        wait_cycles(3);

        check(idle = '1', "Test5: idle asserted when no waves valid");
        check(issue_valid = '0', "Test5: issue_valid deasserted when idle");

        -- Also test: all valid but all barrier-blocked
        wave_valid   <= "1111";
        wave_barrier <= "1111";
        wait_cycles(3);
        check(idle = '1', "Test5: idle when all waves barrier-blocked");
        check(issue_valid = '0', "Test5: no issue when all barrier-blocked");

        -- All valid but all scoreboard-stalled
        wave_barrier <= "0000";
        wave_sb_zero <= "0000";
        wait_cycles(3);
        check(idle = '1', "Test5: idle when all waves scoreboard-stalled");
        check(issue_valid = '0', "Test5: no issue when all sb-stalled");

        -- Clean up
        drain;
        do_reset;

        -----------------------------------------------------------------
        -- Test 6: Wave becomes ready after being blocked
        -----------------------------------------------------------------
        report "Test 6: Wave becomes ready after being blocked";
        wave_valid   <= "1111";
        wave_barrier <= "0010";  -- wave 1 blocked
        wave_sb_zero <= "1111";
        set_wave_pc(0, x"0000A000");
        set_wave_pc(1, x"0000B000");
        set_wave_pc(2, x"0000C000");
        set_wave_pc(3, x"0000D000");

        -- After reset, last_issued=0. Round-robin from 1.
        -- Wave 1 blocked. First ready is wave 2.
        issue_ack_get_id(v_id, "Test6 issue 1");
        check(v_id = 2, "Test6: first issue = wave 2 (skip 1), got " & integer'image(v_id));

        -- Now clear wave 1 barrier
        wave_barrier <= "0000";

        -- Next round-robin from 3: wave 3 ready. Issue wave 3.
        issue_ack_get_id(v_id, "Test6 issue 2");
        check(v_id = 3, "Test6: second issue = wave 3, got " & integer'image(v_id));

        -- Round-robin from 0: wave 0 ready.
        issue_ack_get_id(v_id, "Test6 issue 3");
        check(v_id = 0, "Test6: third issue = wave 0, got " & integer'image(v_id));

        -- Round-robin from 1: wave 1 now unblocked, should be issued.
        issue_ack_get_id(v_id, "Test6 issue 4");
        check(v_id = 1, "Test6: after unblock, issue wave 1, got " & integer'image(v_id));
        check(v_pc = x"0000B000", "Test6: wave 1 PC = 0xB000");

        -- Verify continued round-robin: 2, 3, 0, 1
        issue_ack_get_id(v_id, "Test6 issue 5");
        check(v_id = 2, "Test6: continued rr = wave 2, got " & integer'image(v_id));

        issue_ack_get_id(v_id, "Test6 issue 6");
        check(v_id = 3, "Test6: continued rr = wave 3, got " & integer'image(v_id));

        -----------------------------------------------------------------
        report "=== ALL SM_SCHEDULER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
