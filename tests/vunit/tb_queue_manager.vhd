-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_queue_manager.vhd
-- Standard: VHDL-2008
-- Testbench for GPU queue manager

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_queue_manager is
end entity tb_queue_manager;

architecture sim of tb_queue_manager is

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';

    -- Load interface
    signal load_qid   : std_logic_vector(4 downto 0) := (others => '0');
    signal load_desc  : queue_desc_t := QUEUE_DESC_INIT;
    signal load_valid : std_logic := '0';

    -- Doorbell
    signal db_update : std_logic_vector(GPU_TOTAL_QUEUES - 1 downto 0) :=
        (others => '0');
    signal db_seq    : slv32_array_t(0 to GPU_TOTAL_QUEUES - 1) :=
        (others => (others => '0'));

    -- GFXC grant
    signal gfxc_grant_valid : std_logic;
    signal gfxc_grant_qid   : std_logic_vector(4 downto 0);
    signal gfxc_grant_base  : std_logic_vector(63 downto 0);
    signal gfxc_grant_size  : std_logic_vector(31 downto 0);
    signal gfxc_grant_rptr  : std_logic_vector(31 downto 0);
    signal gfxc_grant_wptr  : std_logic_vector(31 downto 0);
    signal gfxc_accept      : std_logic := '0';
    signal gfxc_release     : std_logic := '0';
    signal gfxc_new_rptr    : std_logic_vector(31 downto 0) := (others => '0');

    -- ASYNC grant (unused)
    signal async_grant_valid : std_logic;
    signal async_grant_qid  : std_logic_vector(4 downto 0);
    signal async_grant_base : std_logic_vector(63 downto 0);
    signal async_grant_size : std_logic_vector(31 downto 0);
    signal async_grant_rptr : std_logic_vector(31 downto 0);
    signal async_grant_wptr : std_logic_vector(31 downto 0);
    signal async_accept     : std_logic := '0';
    signal async_release    : std_logic := '0';
    signal async_new_rptr   : std_logic_vector(31 downto 0) := (others => '0');

    -- COPY grant
    signal copy_grant_valid : std_logic;
    signal copy_grant_qid   : std_logic_vector(4 downto 0);
    signal copy_grant_base  : std_logic_vector(63 downto 0);
    signal copy_grant_size  : std_logic_vector(31 downto 0);
    signal copy_grant_rptr  : std_logic_vector(31 downto 0);
    signal copy_grant_wptr  : std_logic_vector(31 downto 0);
    signal copy_accept      : std_logic := '0';
    signal copy_release     : std_logic := '0';
    signal copy_new_rptr    : std_logic_vector(31 downto 0) := (others => '0');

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

    dut : entity work.queue_manager
        port map (
            clk              => clk,
            rst              => rst,
            load_qid         => load_qid,
            load_desc        => load_desc,
            load_valid       => load_valid,
            db_update        => db_update,
            db_seq           => db_seq,
            gfxc_grant_valid => gfxc_grant_valid,
            gfxc_grant_qid   => gfxc_grant_qid,
            gfxc_grant_base  => gfxc_grant_base,
            gfxc_grant_size  => gfxc_grant_size,
            gfxc_grant_rptr  => gfxc_grant_rptr,
            gfxc_grant_wptr  => gfxc_grant_wptr,
            gfxc_accept      => gfxc_accept,
            gfxc_release     => gfxc_release,
            gfxc_new_rptr    => gfxc_new_rptr,
            async_grant_valid => async_grant_valid,
            async_grant_qid  => async_grant_qid,
            async_grant_base => async_grant_base,
            async_grant_size => async_grant_size,
            async_grant_rptr => async_grant_rptr,
            async_grant_wptr => async_grant_wptr,
            async_accept     => async_accept,
            async_release    => async_release,
            async_new_rptr   => async_new_rptr,
            copy_grant_valid => copy_grant_valid,
            copy_grant_qid   => copy_grant_qid,
            copy_grant_base  => copy_grant_base,
            copy_grant_size  => copy_grant_size,
            copy_grant_rptr  => copy_grant_rptr,
            copy_grant_wptr  => copy_grant_wptr,
            copy_accept      => copy_accept,
            copy_release     => copy_release,
            copy_new_rptr    => copy_new_rptr
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        procedure load_queue(qid : natural;
                            base : std_logic_vector(63 downto 0);
                            size : std_logic_vector(31 downto 0);
                            flags: std_logic_vector(31 downto 0);
                            rp   : natural; wp : natural) is
        begin
            load_qid  <= std_logic_vector(to_unsigned(qid, 5));
            load_desc.ring_base <= base;
            load_desc.ring_size <= size;
            load_desc.q_flags   <= flags;
            load_desc.rptr      <= std_logic_vector(to_unsigned(rp, 32));
            load_desc.wptr      <= std_logic_vector(to_unsigned(wp, 32));
            load_valid <= '1';
            wait until rising_edge(clk);
            load_valid <= '0';
        end procedure;

        -- Build q_flags with engine class and enable
        function make_flags(gfxc, async_c, copy_e : boolean)
            return std_logic_vector is
            variable f : std_logic_vector(31 downto 0) := (others => '0');
        begin
            f(Q_FLAG_ENABLE) := '1';
            if gfxc    then f(Q_FLAG_CLASS_GFXC) := '1'; end if;
            if async_c then f(Q_FLAG_CLASS_ASY)   := '1'; end if;
            if copy_e  then f(Q_FLAG_CLASS_COPY)  := '1'; end if;
            return f;
        end function;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: No grants when empty
        -----------------------------------------------------------------
        report "Test: No grants when empty";
        wait_cycles(3);
        check(gfxc_grant_valid = '0', "No GFXC grant when empty");
        check(async_grant_valid = '0', "No ASYNC grant when empty");
        check(copy_grant_valid = '0', "No COPY grant when empty");

        -----------------------------------------------------------------
        -- Test: Load queue with work, get GFXC grant
        -----------------------------------------------------------------
        report "Test: GFXC grant";
        -- Queue 0: GFXC, ring at 0x1000, size 256, rptr=0, wptr=16
        load_queue(0, x"00000000_00001000", x"00000100",
                   make_flags(true, false, false), 0, 16);
        wait_cycles(3);
        check(gfxc_grant_valid = '1', "GFXC grant asserted");
        check(gfxc_grant_qid = "00000", "GFXC grant qid = 0");
        check(gfxc_grant_base = x"00000000_00001000", "GFXC grant base");
        check(gfxc_grant_rptr = x"00000000", "GFXC grant rptr = 0");
        check(gfxc_grant_wptr = x"00000010", "GFXC grant wptr = 16");

        -----------------------------------------------------------------
        -- Test: Accept and release
        -----------------------------------------------------------------
        report "Test: Accept and release";
        gfxc_accept <= '1';
        wait until rising_edge(clk);
        gfxc_accept <= '0';
        wait_cycles(1);
        -- Grant should clear (queue now busy)
        check(gfxc_grant_valid = '0', "GFXC grant cleared after accept");

        -- Release with new rptr
        gfxc_new_rptr <= x"00000010";  -- consumed 16 bytes
        gfxc_release <= '1';
        wait until rising_edge(clk);
        gfxc_release <= '0';
        wait_cycles(2);
        -- No more work (rptr = wptr), so no new grant
        check(gfxc_grant_valid = '0', "No grant when rptr = wptr");

        -----------------------------------------------------------------
        -- Test: Doorbell updates wptr
        -----------------------------------------------------------------
        report "Test: Doorbell wptr update";
        db_seq(0) <= x"00000020";  -- new wptr = 32
        db_update(0) <= '1';
        wait until rising_edge(clk);
        db_update(0) <= '0';
        wait_cycles(2);
        -- Now queue 0 has work again (rptr=16, wptr=32)
        check(gfxc_grant_valid = '1', "GFXC grant after doorbell");
        check(gfxc_grant_rptr = x"00000010", "Updated rptr = 16");
        check(gfxc_grant_wptr = x"00000020", "Updated wptr = 32");

        -- Accept and consume
        gfxc_accept <= '1';
        wait until rising_edge(clk);
        gfxc_accept <= '0';
        gfxc_new_rptr <= x"00000020";
        gfxc_release <= '1';
        wait until rising_edge(clk);
        gfxc_release <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: COPY engine grant
        -----------------------------------------------------------------
        report "Test: COPY engine grant";
        load_queue(5, x"00000000_00005000", x"00001000",
                   make_flags(false, false, true), 0, 64);
        wait_cycles(3);
        check(copy_grant_valid = '1', "COPY grant asserted");
        check(copy_grant_qid = "00101", "COPY grant qid = 5");

        copy_accept <= '1';
        wait until rising_edge(clk);
        copy_accept <= '0';
        copy_new_rptr <= x"00000040";
        copy_release <= '1';
        wait until rising_edge(clk);
        copy_release <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Round-robin between two GFXC queues
        -----------------------------------------------------------------
        report "Test: Round-robin GFXC";
        -- Load queue 1 and queue 2, both GFXC
        load_queue(1, x"00000000_00002000", x"00000100",
                   make_flags(true, false, false), 0, 16);
        load_queue(2, x"00000000_00003000", x"00000100",
                   make_flags(true, false, false), 0, 16);
        wait_cycles(3);
        check(gfxc_grant_valid = '1', "GFXC RR: first grant");
        -- Accept first
        gfxc_accept <= '1';
        wait until rising_edge(clk);
        gfxc_accept <= '0';
        gfxc_new_rptr <= x"00000010";
        gfxc_release <= '1';
        wait until rising_edge(clk);
        gfxc_release <= '0';
        wait_cycles(3);
        -- Second queue should now get a grant
        check(gfxc_grant_valid = '1', "GFXC RR: second grant");

        gfxc_accept <= '1';
        wait until rising_edge(clk);
        gfxc_accept <= '0';
        gfxc_new_rptr <= x"00000010";
        gfxc_release <= '1';
        wait until rising_edge(clk);
        gfxc_release <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL QUEUE MANAGER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
