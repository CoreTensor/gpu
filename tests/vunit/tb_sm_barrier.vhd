-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_barrier.vhd
-- Standard: VHDL-2008
-- Testbench for sm_barrier (workgroup barrier synchronization)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_barrier is
end entity tb_sm_barrier;

architecture sim of tb_sm_barrier is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Barrier request
    signal bar_valid     : std_logic := '0';
    signal bar_wg_id     : std_logic_vector(7 downto 0) := (others => '0');
    signal bar_num_waves : std_logic_vector(3 downto 0) := (others => '0');

    -- Release output
    signal release_valid : std_logic;
    signal release_wg_id : std_logic_vector(7 downto 0);

    -- Init/free
    signal wg_init_valid : std_logic := '0';
    signal wg_init_id    : std_logic_vector(7 downto 0) := (others => '0');
    signal wg_free_valid : std_logic := '0';
    signal wg_free_id    : std_logic_vector(7 downto 0) := (others => '0');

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

    dut : entity work.sm_barrier
        generic map (
            MAX_WG => 16
        )
        port map (
            clk           => clk,
            rst           => rst,
            bar_valid     => bar_valid,
            bar_wg_id     => bar_wg_id,
            bar_num_waves => bar_num_waves,
            release_valid => release_valid,
            release_wg_id => release_wg_id,
            wg_init_valid => wg_init_valid,
            wg_init_id    => wg_init_id,
            wg_free_valid => wg_free_valid,
            wg_free_id    => wg_free_id
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        procedure init_wg(id : natural) is
        begin
            wg_init_valid <= '1';
            wg_init_id    <= std_logic_vector(to_unsigned(id, 8));
            wait until rising_edge(clk);
            wg_init_valid <= '0';
        end procedure;

        procedure free_wg(id : natural) is
        begin
            wg_free_valid <= '1';
            wg_free_id    <= std_logic_vector(to_unsigned(id, 8));
            wait until rising_edge(clk);
            wg_free_valid <= '0';
        end procedure;

        procedure send_barrier(wg_id : natural; num_waves : natural) is
        begin
            bar_valid     <= '1';
            bar_wg_id     <= std_logic_vector(to_unsigned(wg_id, 8));
            bar_num_waves <= std_logic_vector(to_unsigned(num_waves, 4));
            wait until rising_edge(clk);
            bar_valid     <= '0';
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Single-wave workgroup (trivial)
        -----------------------------------------------------------------
        report "Test 1: Single-wave workgroup";
        init_wg(0);
        wait_cycles(1);

        send_barrier(0, 1);
        -- After the rising edge that latches the barrier, DUT registers
        -- release_valid. We need one more cycle to see it.
        wait until rising_edge(clk);
        check(release_valid = '1', "T1: release_valid asserted");
        check(release_wg_id = std_logic_vector(to_unsigned(0, 8)),
              "T1: release_wg_id = 0");

        wait_cycles(2);
        -- Release should be deasserted now
        check(release_valid = '0', "T1: release_valid deasserted");

        -----------------------------------------------------------------
        -- Test 2: 4-wave workgroup
        -----------------------------------------------------------------
        report "Test 2: 4-wave workgroup";
        init_wg(1);
        wait_cycles(1);

        -- Wave 1
        send_barrier(1, 4);
        wait until rising_edge(clk);
        check(release_valid = '0', "T2: no release after wave 1");

        -- Wave 2
        send_barrier(1, 4);
        wait until rising_edge(clk);
        check(release_valid = '0', "T2: no release after wave 2");

        -- Wave 3
        send_barrier(1, 4);
        wait until rising_edge(clk);
        check(release_valid = '0', "T2: no release after wave 3");

        -- Wave 4 (should trigger release)
        send_barrier(1, 4);
        wait until rising_edge(clk);
        check(release_valid = '1', "T2: release_valid after wave 4");
        check(release_wg_id = std_logic_vector(to_unsigned(1, 8)),
              "T2: release_wg_id = 1");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Two workgroups, independent barriers
        -----------------------------------------------------------------
        report "Test 3: Two workgroups interleaved";
        init_wg(2);
        init_wg(3);
        wait_cycles(1);

        -- wg2 wave 1 (of 2)
        send_barrier(2, 2);
        wait until rising_edge(clk);
        check(release_valid = '0', "T3: no release after wg2 wave 1");

        -- wg3 wave 1 (of 3)
        send_barrier(3, 3);
        wait until rising_edge(clk);
        check(release_valid = '0', "T3: no release after wg3 wave 1");

        -- wg2 wave 2 (of 2) -> should release wg2
        send_barrier(2, 2);
        wait until rising_edge(clk);
        check(release_valid = '1', "T3: release_valid for wg2");
        check(release_wg_id = std_logic_vector(to_unsigned(2, 8)),
              "T3: release_wg_id = 2");

        -- wg3 wave 2 (of 3) -> no release yet
        send_barrier(3, 3);
        wait until rising_edge(clk);
        check(release_valid = '0', "T3: no release after wg3 wave 2");

        -- wg3 wave 3 (of 3) -> should release wg3
        send_barrier(3, 3);
        wait until rising_edge(clk);
        check(release_valid = '1', "T3: release_valid for wg3");
        check(release_wg_id = std_logic_vector(to_unsigned(3, 8)),
              "T3: release_wg_id = 3");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Barrier reuse (same workgroup, 2nd round)
        -----------------------------------------------------------------
        report "Test 4: Barrier reuse after release";
        init_wg(0);
        wait_cycles(1);

        -- First round: 2 waves
        send_barrier(0, 2);
        wait until rising_edge(clk);
        check(release_valid = '0', "T4: no release after round1 wave 1");

        send_barrier(0, 2);
        wait until rising_edge(clk);
        check(release_valid = '1', "T4: release after round1 wave 2");

        -- Second round: counter was reset by release, send 2 more
        send_barrier(0, 2);
        wait until rising_edge(clk);
        check(release_valid = '0', "T4: no release after round2 wave 1");

        send_barrier(0, 2);
        wait until rising_edge(clk);
        check(release_valid = '1', "T4: release after round2 wave 2");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: wg_free resets counter
        -----------------------------------------------------------------
        report "Test 5: wg_free resets counter";
        init_wg(5);
        wait_cycles(1);

        -- Send 1 barrier (of 3 needed)
        send_barrier(5, 3);
        wait until rising_edge(clk);
        check(release_valid = '0', "T5: no release after 1 of 3");

        -- Free the workgroup (resets counter)
        free_wg(5);
        wait_cycles(1);

        -- Re-init and send 3 fresh barriers
        init_wg(5);
        wait_cycles(1);

        send_barrier(5, 3);
        wait until rising_edge(clk);
        check(release_valid = '0', "T5: no release after fresh wave 1");

        send_barrier(5, 3);
        wait until rising_edge(clk);
        check(release_valid = '0', "T5: no release after fresh wave 2");

        send_barrier(5, 3);
        wait until rising_edge(clk);
        check(release_valid = '1', "T5: release after fresh wave 3");
        check(release_wg_id = std_logic_vector(to_unsigned(5, 8)),
              "T5: release_wg_id = 5");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL SM_BARRIER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
