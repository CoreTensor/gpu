-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_wave_state.vhd
-- Standard: VHDL-2008
-- Testbench for sm_wave_state: wave allocation, init, free, read,
-- PC/exec update, barrier, scoreboard, reconvergence stack.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_wave_state is
end entity tb_sm_wave_state;

architecture sim of tb_sm_wave_state is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Alloc
    signal alloc_req   : std_logic := '0';
    signal alloc_valid : std_logic;
    signal alloc_id    : std_logic_vector(3 downto 0);

    -- Init
    signal init_valid   : std_logic := '0';
    signal init_id      : std_logic_vector(3 downto 0) := (others => '0');
    signal init_pc      : std_logic_vector(31 downto 0) := (others => '0');
    signal init_exec    : std_logic_vector(15 downto 0) := (others => '0');
    signal init_wg_id   : std_logic_vector(7 downto 0) := (others => '0');
    signal init_wave_id : std_logic_vector(3 downto 0) := (others => '0');

    -- Free
    signal free_valid : std_logic := '0';
    signal free_id    : std_logic_vector(3 downto 0) := (others => '0');

    -- Read
    signal rd_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_state : wave_state_t;

    -- Update PC
    signal upd_pc_valid : std_logic := '0';
    signal upd_pc_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal upd_pc       : std_logic_vector(31 downto 0) := (others => '0');

    -- Update exec mask
    signal upd_exec_valid : std_logic := '0';
    signal upd_exec_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal upd_exec       : std_logic_vector(15 downto 0) := (others => '0');

    -- Barrier
    signal bar_set_valid : std_logic := '0';
    signal bar_set_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal bar_clr_valid : std_logic := '0';
    signal bar_clr_id    : std_logic_vector(3 downto 0) := (others => '0');

    -- Scoreboard
    signal sb_set_valid : std_logic := '0';
    signal sb_set_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal sb_set_mask  : std_logic_vector(63 downto 0) := (others => '0');
    signal sb_clr_valid : std_logic := '0';
    signal sb_clr_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal sb_clr_mask  : std_logic_vector(63 downto 0) := (others => '0');

    -- Reconv stack
    signal reconv_push_valid : std_logic := '0';
    signal reconv_push_id    : std_logic_vector(3 downto 0) := (others => '0');
    signal reconv_push_pc    : std_logic_vector(31 downto 0) := (others => '0');
    signal reconv_push_mask  : std_logic_vector(15 downto 0) := (others => '0');
    signal reconv_pop_valid  : std_logic := '0';
    signal reconv_pop_id     : std_logic_vector(3 downto 0) := (others => '0');
    signal reconv_pop_pc     : std_logic_vector(31 downto 0);
    signal reconv_pop_mask   : std_logic_vector(15 downto 0);
    signal reconv_empty      : std_logic;

    -- Status
    signal num_free : std_logic_vector(4 downto 0);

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

    dut : entity work.sm_wave_state
        generic map (
            NUM_WAVES    => 16,
            RECONV_DEPTH => 8
        )
        port map (
            clk               => clk,
            rst               => rst,
            alloc_req         => alloc_req,
            alloc_valid       => alloc_valid,
            alloc_id          => alloc_id,
            init_valid        => init_valid,
            init_id           => init_id,
            init_pc           => init_pc,
            init_exec         => init_exec,
            init_wg_id        => init_wg_id,
            init_wave_id      => init_wave_id,
            free_valid        => free_valid,
            free_id           => free_id,
            rd_id             => rd_id,
            rd_state          => rd_state,
            upd_pc_valid      => upd_pc_valid,
            upd_pc_id         => upd_pc_id,
            upd_pc            => upd_pc,
            upd_exec_valid    => upd_exec_valid,
            upd_exec_id       => upd_exec_id,
            upd_exec          => upd_exec,
            bar_set_valid     => bar_set_valid,
            bar_set_id        => bar_set_id,
            bar_clr_valid     => bar_clr_valid,
            bar_clr_id        => bar_clr_id,
            sb_set_valid      => sb_set_valid,
            sb_set_id         => sb_set_id,
            sb_set_mask       => sb_set_mask,
            sb_clr_valid      => sb_clr_valid,
            sb_clr_id         => sb_clr_id,
            sb_clr_mask       => sb_clr_mask,
            reconv_push_valid => reconv_push_valid,
            reconv_push_id    => reconv_push_id,
            reconv_push_pc    => reconv_push_pc,
            reconv_push_mask  => reconv_push_mask,
            reconv_pop_valid  => reconv_pop_valid,
            reconv_pop_id     => reconv_pop_id,
            reconv_pop_pc     => reconv_pop_pc,
            reconv_pop_mask   => reconv_pop_mask,
            reconv_empty      => reconv_empty,
            num_free          => num_free
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Read wave state: set rd_id, wait 1 cycle for registered output,
        -- then wait 1 more cycle so stim process sees the updated rd_state.
        procedure read_wave(id : std_logic_vector(3 downto 0)) is
        begin
            rd_id <= id;
            wait until rising_edge(clk);  -- DUT registers rd_state_r
            wait until rising_edge(clk);  -- stim sees updated rd_state
        end procedure;

        -- Allocate and init a wave in one sequence.
        -- Returns the allocated id via alloc_id (combinational).
        procedure alloc_and_init(pc   : std_logic_vector(31 downto 0);
                                 exec : std_logic_vector(15 downto 0);
                                 wg   : std_logic_vector(7 downto 0);
                                 wid  : std_logic_vector(3 downto 0)) is
        begin
            -- alloc_valid/alloc_id are combinational, visible same cycle
            alloc_req <= '1';
            wait until rising_edge(clk);
            alloc_req <= '0';

            -- Init with the id we got from alloc
            init_valid   <= '1';
            init_id      <= alloc_id;
            init_pc      <= pc;
            init_exec    <= exec;
            init_wg_id   <= wg;
            init_wave_id <= wid;
            wait until rising_edge(clk);
            init_valid <= '0';
        end procedure;

        variable saved_id : std_logic_vector(3 downto 0);

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Alloc all 16 waves, verify num_free decrements
        -----------------------------------------------------------------
        report "Test 1: Alloc all 16 waves";

        -- After reset, all 16 slots should be free
        check(unsigned(num_free) = 16,
              "T1: num_free=16 after reset");

        for i in 0 to 15 loop
            -- alloc_valid is combinational, should be '1' before we alloc
            check(alloc_valid = '1',
                  "T1: alloc_valid='1' before alloc " & integer'image(i));

            alloc_and_init(
                pc   => std_logic_vector(to_unsigned(16#100# * i, 32)),
                exec => x"FFFF",
                wg   => std_logic_vector(to_unsigned(i, 8)),
                wid  => std_logic_vector(to_unsigned(i, 4))
            );

            -- After init, free_mask bit is cleared (combinational num_free)
            wait_cycles(1);
            check(unsigned(num_free) = to_unsigned(15 - i, 5),
                  "T1: num_free=" & integer'image(15 - i) &
                  " after alloc " & integer'image(i));
        end loop;

        -- All 16 allocated: alloc_valid should be '0'
        check(alloc_valid = '0', "T1: alloc_valid='0' when full");
        check(unsigned(num_free) = 0, "T1: num_free=0 when full");

        -- Verify wave 7 state via read port
        read_wave(x"7");
        check(rd_state.valid = '1', "T1: wave 7 valid");
        check(rd_state.pc = std_logic_vector(to_unsigned(16#100# * 7, 32)),
              "T1: wave 7 PC");
        check(rd_state.exec_mask = x"FFFF", "T1: wave 7 exec_mask");
        check(rd_state.wg_id = std_logic_vector(to_unsigned(7, 8)),
              "T1: wave 7 wg_id");
        check(rd_state.wave_id = std_logic_vector(to_unsigned(7, 4)),
              "T1: wave 7 wave_id");
        check(rd_state.barrier_wait = '0', "T1: wave 7 barrier_wait=0");
        check(rd_state.scoreboard = x"0000000000000000",
              "T1: wave 7 scoreboard=0");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Free one wave, re-alloc
        -----------------------------------------------------------------
        report "Test 2: Free wave 5 and re-alloc";

        -- Free wave 5
        free_valid <= '1';
        free_id    <= x"5";
        wait until rising_edge(clk);
        free_valid <= '0';
        wait_cycles(1);

        check(unsigned(num_free) = 1, "T2: num_free=1 after free");
        check(alloc_valid = '1', "T2: alloc_valid='1' after free");
        check(alloc_id = x"5", "T2: alloc_id=5 (recycled slot)");

        -- Re-alloc and init with new PC
        alloc_and_init(
            pc   => x"CAFE0000",
            exec => x"FFFF",
            wg   => x"55",
            wid  => x"5"
        );
        wait_cycles(1);

        check(unsigned(num_free) = 0, "T2: num_free=0 after re-alloc");

        -- Read back wave 5
        read_wave(x"5");
        check(rd_state.valid = '1', "T2: wave 5 valid after re-init");
        check(rd_state.pc = x"CAFE0000", "T2: wave 5 new PC");
        check(rd_state.wg_id = x"55", "T2: wave 5 new wg_id");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: PC update
        -----------------------------------------------------------------
        report "Test 3: PC update on wave 3";

        upd_pc_valid <= '1';
        upd_pc_id    <= x"3";
        upd_pc       <= x"DEAD0000";
        wait until rising_edge(clk);
        upd_pc_valid <= '0';

        -- Read wave 3
        read_wave(x"3");
        check(rd_state.pc = x"DEAD0000", "T3: wave 3 PC updated");
        check(rd_state.exec_mask = x"FFFF", "T3: wave 3 exec_mask unchanged");

        -- Check wave 2 unaffected
        read_wave(x"2");
        check(rd_state.pc = std_logic_vector(to_unsigned(16#100# * 2, 32)),
              "T3: wave 2 PC unaffected");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Exec mask update
        -----------------------------------------------------------------
        report "Test 4: Exec mask update on wave 2";

        upd_exec_valid <= '1';
        upd_exec_id    <= x"2";
        upd_exec       <= x"00FF";
        wait until rising_edge(clk);
        upd_exec_valid <= '0';

        -- Read wave 2
        read_wave(x"2");
        check(rd_state.exec_mask = x"00FF", "T4: wave 2 exec_mask updated");
        check(rd_state.pc = std_logic_vector(to_unsigned(16#100# * 2, 32)),
              "T4: wave 2 PC unchanged");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: Barrier set/clear
        -----------------------------------------------------------------
        report "Test 5: Barrier set/clear on wave 4";

        -- Set barrier on wave 4
        bar_set_valid <= '1';
        bar_set_id    <= x"4";
        wait until rising_edge(clk);
        bar_set_valid <= '0';

        read_wave(x"4");
        check(rd_state.barrier_wait = '1', "T5: wave 4 barrier_wait='1'");

        -- Clear barrier on wave 4
        bar_clr_valid <= '1';
        bar_clr_id    <= x"4";
        wait until rising_edge(clk);
        bar_clr_valid <= '0';

        read_wave(x"4");
        check(rd_state.barrier_wait = '0', "T5: wave 4 barrier_wait='0'");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: Scoreboard set/clear
        -----------------------------------------------------------------
        report "Test 6: Scoreboard set/clear on wave 1";

        -- Set scoreboard bits 0-3 on wave 1
        sb_set_valid <= '1';
        sb_set_id    <= x"1";
        sb_set_mask  <= x"000000000000000F";
        wait until rising_edge(clk);
        sb_set_valid <= '0';

        read_wave(x"1");
        check(rd_state.scoreboard = x"000000000000000F",
              "T6: wave 1 scoreboard bits 0-3 set");

        -- Clear bits 0-1
        sb_clr_valid <= '1';
        sb_clr_id    <= x"1";
        sb_clr_mask  <= x"0000000000000003";
        wait until rising_edge(clk);
        sb_clr_valid <= '0';

        read_wave(x"1");
        check(rd_state.scoreboard = x"000000000000000C",
              "T6: wave 1 scoreboard bits 2-3 remain");

        -- Clear bits 2-3
        sb_clr_valid <= '1';
        sb_clr_id    <= x"1";
        sb_clr_mask  <= x"000000000000000C";
        wait until rising_edge(clk);
        sb_clr_valid <= '0';

        read_wave(x"1");
        check(rd_state.scoreboard = x"0000000000000000",
              "T6: wave 1 scoreboard=0");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: Reconvergence stack (push 3, pop 3, verify LIFO)
        -----------------------------------------------------------------
        report "Test 7: Reconvergence stack LIFO on wave 0";

        -- Check reconv_empty for wave 0 (rd_id based)
        rd_id <= x"0";
        wait_cycles(2);
        check(reconv_empty = '1', "T7: wave 0 reconv stack initially empty");

        -- Push {pc=0x100, mask=0xFF00}
        reconv_push_valid <= '1';
        reconv_push_id    <= x"0";
        reconv_push_pc    <= x"00000100";
        reconv_push_mask  <= x"FF00";
        wait until rising_edge(clk);
        reconv_push_valid <= '0';

        -- Push {pc=0x200, mask=0x00FF}
        reconv_push_valid <= '1';
        reconv_push_id    <= x"0";
        reconv_push_pc    <= x"00000200";
        reconv_push_mask  <= x"00FF";
        wait until rising_edge(clk);
        reconv_push_valid <= '0';

        -- Push {pc=0x300, mask=0x0F0F}
        reconv_push_valid <= '1';
        reconv_push_id    <= x"0";
        reconv_push_pc    <= x"00000300";
        reconv_push_mask  <= x"0F0F";
        wait until rising_edge(clk);
        reconv_push_valid <= '0';

        -- reconv_empty should be '0' (rd_id still x"0")
        rd_id <= x"0";
        wait_cycles(2);
        check(reconv_empty = '0', "T7: wave 0 reconv stack not empty after 3 pushes");

        -- Pop 1: expect {pc=0x300, mask=0x0F0F}
        reconv_pop_valid <= '1';
        reconv_pop_id    <= x"0";
        wait until rising_edge(clk);
        reconv_pop_valid <= '0';
        wait until rising_edge(clk);  -- registered output
        check(reconv_pop_pc = x"00000300",
              "T7: pop1 pc=0x300");
        check(reconv_pop_mask = x"0F0F",
              "T7: pop1 mask=0x0F0F");

        -- Pop 2: expect {pc=0x200, mask=0x00FF}
        reconv_pop_valid <= '1';
        reconv_pop_id    <= x"0";
        wait until rising_edge(clk);
        reconv_pop_valid <= '0';
        wait until rising_edge(clk);
        check(reconv_pop_pc = x"00000200",
              "T7: pop2 pc=0x200");
        check(reconv_pop_mask = x"00FF",
              "T7: pop2 mask=0x00FF");

        -- Pop 3: expect {pc=0x100, mask=0xFF00}
        reconv_pop_valid <= '1';
        reconv_pop_id    <= x"0";
        wait until rising_edge(clk);
        reconv_pop_valid <= '0';
        wait until rising_edge(clk);
        check(reconv_pop_pc = x"00000100",
              "T7: pop3 pc=0x100");
        check(reconv_pop_mask = x"FF00",
              "T7: pop3 mask=0xFF00");

        -- reconv_empty should be '1' now
        rd_id <= x"0";
        wait_cycles(2);
        check(reconv_empty = '1', "T7: wave 0 reconv stack empty after 3 pops");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: Init clears reconv stack
        -----------------------------------------------------------------
        report "Test 8: Init clears reconv stack on wave 0";

        -- Push something on wave 0's stack
        reconv_push_valid <= '1';
        reconv_push_id    <= x"0";
        reconv_push_pc    <= x"AAAABBBB";
        reconv_push_mask  <= x"1234";
        wait until rising_edge(clk);
        reconv_push_valid <= '0';

        -- Verify not empty
        rd_id <= x"0";
        wait_cycles(2);
        check(reconv_empty = '0', "T8: wave 0 reconv stack not empty before re-init");

        -- Re-init wave 0 with new PC
        init_valid   <= '1';
        init_id      <= x"0";
        init_pc      <= x"99990000";
        init_exec    <= x"FFFF";
        init_wg_id   <= x"00";
        init_wave_id <= x"0";
        wait until rising_edge(clk);
        init_valid <= '0';

        -- reconv_empty should be '1' (sp reset to 0)
        rd_id <= x"0";
        wait_cycles(2);
        check(reconv_empty = '1', "T8: wave 0 reconv stack empty after re-init");

        -- Verify new PC
        read_wave(x"0");
        check(rd_state.pc = x"99990000", "T8: wave 0 PC after re-init");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 9: Simultaneous scoreboard set+clear on same wave
        -----------------------------------------------------------------
        report "Test 9: Simultaneous scoreboard set+clear on wave 2";

        -- First set bits 0-3 on wave 2
        sb_set_valid <= '1';
        sb_set_id    <= x"2";
        sb_set_mask  <= x"000000000000000F";
        wait until rising_edge(clk);
        sb_set_valid <= '0';
        wait_cycles(1);

        -- Simultaneous: set bits 4-7 AND clear bits 0-1 on same wave
        sb_set_valid <= '1';
        sb_set_id    <= x"2";
        sb_set_mask  <= x"00000000000000F0";
        sb_clr_valid <= '1';
        sb_clr_id    <= x"2";
        sb_clr_mask  <= x"0000000000000003";
        wait until rising_edge(clk);
        sb_set_valid <= '0';
        sb_clr_valid <= '0';

        read_wave(x"2");
        -- Expected: started with 0x0F, set 0xF0, clear 0x03 → 0xFC
        check(rd_state.scoreboard = x"00000000000000FC",
              "T9: simultaneous set+clear: 0x0F | 0xF0 & ~0x03 = 0xFC");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL SM_WAVE_STATE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
