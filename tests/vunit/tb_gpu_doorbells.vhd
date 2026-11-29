-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_doorbells.vhd
-- Standard: VHDL-2008
-- Testbench for GPU doorbell register file

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_gpu_doorbells is
end entity tb_gpu_doorbells;

architecture sim of tb_gpu_doorbells is

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';
    signal db_addr   : std_logic_vector(4 downto 0)  := (others => '0');
    signal db_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal db_wen    : std_logic := '0';
    signal db_seq    : slv32_array_t(0 to GPU_TOTAL_QUEUES - 1);
    signal db_update : std_logic_vector(GPU_TOTAL_QUEUES - 1 downto 0);

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    -- Watchdog: kill simulation if it runs too long
    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gpu_doorbells
        port map (
            clk       => clk,
            rst       => rst,
            db_addr   => db_addr,
            db_wdata  => db_wdata,
            db_wen    => db_wen,
            db_seq    => db_seq,
            db_update => db_update
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        -- Ring doorbell: set addr/data/wen, wait for DUT capture + propagation
        procedure ring_doorbell(qid : natural; data : std_logic_vector(31 downto 0)) is
        begin
            db_addr  <= std_logic_vector(to_unsigned(qid, 5));
            db_wdata <= data;
            db_wen   <= '1';
            wait until rising_edge(clk);  -- DUT captures
            db_wen <= '0';
            wait until rising_edge(clk);  -- Updates visible
        end procedure;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Reset state
        -----------------------------------------------------------------
        report "Test: Reset state";
        check(db_seq(0) = x"00000000", "Queue 0 seq = 0 after reset");
        check(db_seq(31) = x"00000000", "Queue 31 seq = 0 after reset");
        check(db_update = x"00000000", "No update pulses after reset");

        -----------------------------------------------------------------
        -- Test: Simple doorbell write
        -----------------------------------------------------------------
        report "Test: Simple doorbell write";
        ring_doorbell(0, x"00000001");
        check(db_update(0) = '1', "Queue 0 update pulse");
        check(db_seq(0) = x"00000001", "Queue 0 seq = 1");

        wait_cycles(1);
        -- Update pulse should clear
        check(db_update(0) = '0', "Queue 0 update pulse cleared");
        check(db_seq(0) = x"00000001", "Queue 0 seq still 1");

        -----------------------------------------------------------------
        -- Test: Multiple queues
        -----------------------------------------------------------------
        report "Test: Multiple queues";
        ring_doorbell(5, x"0000002A");
        check(db_update(5) = '1', "Queue 5 update pulse");
        check(db_seq(5) = x"0000002A", "Queue 5 seq = 42");
        -- Queue 0 unchanged
        check(db_seq(0) = x"00000001", "Queue 0 not affected");

        wait_cycles(1);

        ring_doorbell(31, x"DEADBEEF");
        check(db_update(31) = '1', "Queue 31 update pulse");
        check(db_seq(31) = x"DEADBEEF", "Queue 31 seq");

        wait_cycles(1);

        -----------------------------------------------------------------
        -- Test: Overwrite same queue
        -----------------------------------------------------------------
        report "Test: Overwrite same queue";
        ring_doorbell(0, x"00000002");
        check(db_seq(0) = x"00000002", "Queue 0 seq = 2");
        wait_cycles(1);

        ring_doorbell(0, x"00000003");
        check(db_seq(0) = x"00000003", "Queue 0 seq = 3");
        wait_cycles(1);

        -----------------------------------------------------------------
        -- Test: No write when wen=0
        -----------------------------------------------------------------
        report "Test: No write when wen=0";
        db_addr  <= "00000";
        db_wdata <= x"FFFFFFFF";
        db_wen   <= '0';
        wait_cycles(1);
        check(db_seq(0) = x"00000003", "Queue 0 unchanged without wen");
        check(db_update = x"00000000", "No spurious update");

        -----------------------------------------------------------------
        -- Test: Back-to-back writes to different queues
        -----------------------------------------------------------------
        report "Test: Back-to-back writes";
        ring_doorbell(10, x"00000064");
        -- Immediately write another
        ring_doorbell(11, x"000000C8");
        check(db_update(11) = '1', "Queue 11 update pulse");
        check(db_seq(10) = x"00000064", "Queue 10 seq = 100");
        check(db_seq(11) = x"000000C8", "Queue 11 seq = 200");
        wait_cycles(1);

        -----------------------------------------------------------------
        report "=== ALL GPU DOORBELLS TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
