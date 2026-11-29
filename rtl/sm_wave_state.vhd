-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_wave_state.vhd
-- Standard: VHDL-2008
-- Wave state management for a streaming multiprocessor (SM).
-- Stores per-wave state, free-list bitmap, reconvergence stacks.
-- Single clocked process for all state updates.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.safe_numeric_pkg.all;

entity sm_wave_state is
    generic (
        NUM_WAVES    : positive := 16;
        RECONV_DEPTH : positive := 8
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Allocate a wave slot
        alloc_req    : in  std_logic;
        alloc_valid  : out std_logic;  -- '1' if slot available
        alloc_id     : out std_logic_vector(3 downto 0);

        -- Initialize allocated wave
        init_valid   : in  std_logic;
        init_id      : in  std_logic_vector(3 downto 0);
        init_pc      : in  std_logic_vector(31 downto 0);
        init_exec    : in  std_logic_vector(15 downto 0);
        init_wg_id   : in  std_logic_vector(7 downto 0);
        init_wave_id : in  std_logic_vector(3 downto 0);

        -- Free a wave slot
        free_valid   : in  std_logic;
        free_id      : in  std_logic_vector(3 downto 0);

        -- Read port (combinational, 1 cycle latency)
        rd_id        : in  std_logic_vector(3 downto 0);
        rd_state     : out wave_state_t;

        -- Update PC
        upd_pc_valid : in  std_logic;
        upd_pc_id    : in  std_logic_vector(3 downto 0);
        upd_pc       : in  std_logic_vector(31 downto 0);

        -- Update exec mask
        upd_exec_valid : in  std_logic;
        upd_exec_id    : in  std_logic_vector(3 downto 0);
        upd_exec       : in  std_logic_vector(15 downto 0);

        -- Barrier
        bar_set_valid : in  std_logic;
        bar_set_id    : in  std_logic_vector(3 downto 0);
        bar_clr_valid : in  std_logic;
        bar_clr_id    : in  std_logic_vector(3 downto 0);

        -- Scoreboard (64-bit mask of pending regs)
        sb_set_valid  : in  std_logic;
        sb_set_id     : in  std_logic_vector(3 downto 0);
        sb_set_mask   : in  std_logic_vector(63 downto 0);
        sb_clr_valid  : in  std_logic;
        sb_clr_id     : in  std_logic_vector(3 downto 0);
        sb_clr_mask   : in  std_logic_vector(63 downto 0);

        -- Reconvergence stack
        reconv_push_valid : in  std_logic;
        reconv_push_id    : in  std_logic_vector(3 downto 0);
        reconv_push_pc    : in  std_logic_vector(31 downto 0);
        reconv_push_mask  : in  std_logic_vector(15 downto 0);

        reconv_pop_valid  : in  std_logic;
        reconv_pop_id     : in  std_logic_vector(3 downto 0);
        reconv_pop_pc     : out std_logic_vector(31 downto 0);
        reconv_pop_mask   : out std_logic_vector(15 downto 0);
        reconv_empty      : out std_logic;  -- '1' if stack empty for rd_id

        -- Status
        num_free     : out std_logic_vector(4 downto 0)  -- count of free slots
    );
end entity sm_wave_state;

architecture rtl of sm_wave_state is

    ---------------------------------------------------------------------------
    -- Wave state array
    ---------------------------------------------------------------------------
    type wave_array_t is array (0 to NUM_WAVES - 1) of wave_state_t;
    signal waves : wave_array_t := (others => WAVE_STATE_INIT);

    ---------------------------------------------------------------------------
    -- Free list bitmap
    ---------------------------------------------------------------------------
    signal free_mask : std_logic_vector(NUM_WAVES - 1 downto 0)
                       := (others => '1');

    ---------------------------------------------------------------------------
    -- Reconvergence stack types
    ---------------------------------------------------------------------------
    type reconv_entry_t is record
        pc   : std_logic_vector(31 downto 0);
        mask : std_logic_vector(15 downto 0);
    end record reconv_entry_t;

    constant RECONV_ENTRY_INIT : reconv_entry_t := (
        pc   => (others => '0'),
        mask => (others => '0')
    );

    type reconv_stack_t is array (0 to RECONV_DEPTH - 1) of reconv_entry_t;
    type reconv_stack_array_t is array (0 to NUM_WAVES - 1) of reconv_stack_t;
    signal reconv_stacks : reconv_stack_array_t
                           := (others => (others => RECONV_ENTRY_INIT));

    -- Stack pointers (0 = empty, RECONV_DEPTH = full)
    type sp_array_t is array (0 to NUM_WAVES - 1) of
        unsigned(3 downto 0);  -- enough bits for RECONV_DEPTH up to 15
    signal sp : sp_array_t := (others => (others => '0'));

    ---------------------------------------------------------------------------
    -- Registered read output
    ---------------------------------------------------------------------------
    signal rd_state_r      : wave_state_t := WAVE_STATE_INIT;
    signal reconv_pop_pc_r : std_logic_vector(31 downto 0) := (others => '0');
    signal reconv_pop_mask_r : std_logic_vector(15 downto 0) := (others => '0');
    signal reconv_empty_r  : std_logic := '1';

    ---------------------------------------------------------------------------
    -- Priority encoder: find lowest set bit in free_mask
    ---------------------------------------------------------------------------
    function find_lowest_set(mask : std_logic_vector) return natural is
    begin
        for i in mask'low to mask'high loop
            if mask(i) = '1' then
                return i;
            end if;
        end loop;
        return 0;
    end function find_lowest_set;

    ---------------------------------------------------------------------------
    -- Popcount: count set bits
    ---------------------------------------------------------------------------
    function popcount(mask : std_logic_vector) return unsigned is
        variable cnt : unsigned(4 downto 0) := (others => '0');
    begin
        for i in mask'range loop
            if mask(i) = '1' then
                cnt := cnt + 1;
            end if;
        end loop;
        return cnt;
    end function popcount;

    ---------------------------------------------------------------------------
    -- Internal combinational signals for alloc
    ---------------------------------------------------------------------------
    signal any_free   : std_logic;
    signal lowest_idx : natural range 0 to NUM_WAVES - 1;

begin

    ---------------------------------------------------------------------------
    -- Combinational alloc outputs (not clocked — available same cycle)
    ---------------------------------------------------------------------------
    any_free   <= '0' when unsigned(free_mask) = 0 else '1';
    lowest_idx <= find_lowest_set(free_mask);

    alloc_valid <= any_free;
    alloc_id    <= std_logic_vector(to_unsigned(lowest_idx, 4));

    ---------------------------------------------------------------------------
    -- Registered outputs
    ---------------------------------------------------------------------------
    rd_state        <= rd_state_r;
    reconv_pop_pc   <= reconv_pop_pc_r;
    reconv_pop_mask <= reconv_pop_mask_r;
    reconv_empty    <= reconv_empty_r;

    ---------------------------------------------------------------------------
    -- Combinational status: free slot count
    ---------------------------------------------------------------------------
    num_free <= std_logic_vector(popcount(free_mask));

    ---------------------------------------------------------------------------
    -- Main clocked process — all state updates
    ---------------------------------------------------------------------------
    process(clk)
        variable idx : natural range 0 to NUM_WAVES - 1;
        variable cur_sp : unsigned(3 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                waves        <= (others => WAVE_STATE_INIT);
                free_mask    <= (others => '1');
                reconv_stacks <= (others => (others => RECONV_ENTRY_INIT));
                sp           <= (others => (others => '0'));
                rd_state_r   <= WAVE_STATE_INIT;
                reconv_pop_pc_r   <= (others => '0');
                reconv_pop_mask_r <= (others => '0');
                reconv_empty_r    <= '1';
            else
                ---------------------------------------------------------------
                -- Init (highest priority) — initialize a wave slot
                ---------------------------------------------------------------
                if init_valid = '1' then
                    idx := safe_to_nat(unsigned(init_id));
                    waves(idx).valid        <= '1';
                    waves(idx).pc           <= init_pc;
                    waves(idx).exec_mask    <= init_exec;
                    waves(idx).wg_id        <= init_wg_id;
                    waves(idx).wave_id      <= init_wave_id;
                    waves(idx).barrier_wait <= '0';
                    waves(idx).scoreboard   <= (others => '0');
                    free_mask(idx) <= '0';
                    sp(idx)        <= (others => '0');
                end if;

                ---------------------------------------------------------------
                -- Free — release a wave slot
                ---------------------------------------------------------------
                if free_valid = '1' then
                    idx := safe_to_nat(unsigned(free_id));
                    waves(idx).valid <= '0';
                    free_mask(idx)   <= '1';
                end if;

                ---------------------------------------------------------------
                -- Update PC
                ---------------------------------------------------------------
                if upd_pc_valid = '1' then
                    idx := safe_to_nat(unsigned(upd_pc_id));
                    waves(idx).pc <= upd_pc;
                end if;

                ---------------------------------------------------------------
                -- Update exec mask
                ---------------------------------------------------------------
                if upd_exec_valid = '1' then
                    idx := safe_to_nat(unsigned(upd_exec_id));
                    waves(idx).exec_mask <= upd_exec;
                end if;

                ---------------------------------------------------------------
                -- Barrier set
                ---------------------------------------------------------------
                if bar_set_valid = '1' then
                    idx := safe_to_nat(unsigned(bar_set_id));
                    waves(idx).barrier_wait <= '1';
                end if;

                ---------------------------------------------------------------
                -- Barrier clear
                ---------------------------------------------------------------
                if bar_clr_valid = '1' then
                    idx := safe_to_nat(unsigned(bar_clr_id));
                    waves(idx).barrier_wait <= '0';
                end if;

                ---------------------------------------------------------------
                -- Scoreboard set/clear (atomic when both target same wave)
                ---------------------------------------------------------------
                if sb_set_valid = '1' and sb_clr_valid = '1'
                   and sb_set_id = sb_clr_id then
                    -- Simultaneous set+clear on same wave: apply both
                    idx := safe_to_nat(unsigned(sb_set_id));
                    waves(idx).scoreboard <=
                        (waves(idx).scoreboard or sb_set_mask) and not sb_clr_mask;
                elsif sb_set_valid = '1' then
                    idx := safe_to_nat(unsigned(sb_set_id));
                    waves(idx).scoreboard <= waves(idx).scoreboard or sb_set_mask;
                elsif sb_clr_valid = '1' then
                    idx := safe_to_nat(unsigned(sb_clr_id));
                    waves(idx).scoreboard <= waves(idx).scoreboard and not sb_clr_mask;
                end if;

                ---------------------------------------------------------------
                -- Reconvergence stack push
                ---------------------------------------------------------------
                if reconv_push_valid = '1' then
                    idx    := safe_to_nat(unsigned(reconv_push_id));
                    cur_sp := sp(idx);
                    if cur_sp < RECONV_DEPTH then
                        reconv_stacks(idx)(safe_to_nat(cur_sp)).pc   <= reconv_push_pc;
                        reconv_stacks(idx)(safe_to_nat(cur_sp)).mask <= reconv_push_mask;
                        sp(idx) <= cur_sp + 1;
                    end if;
                end if;

                ---------------------------------------------------------------
                -- Reconvergence stack pop
                ---------------------------------------------------------------
                if reconv_pop_valid = '1' then
                    idx    := safe_to_nat(unsigned(reconv_pop_id));
                    cur_sp := sp(idx);
                    if cur_sp > 0 then
                        reconv_pop_pc_r   <= reconv_stacks(idx)(safe_to_nat(cur_sp - 1)).pc;
                        reconv_pop_mask_r <= reconv_stacks(idx)(safe_to_nat(cur_sp - 1)).mask;
                        sp(idx) <= cur_sp - 1;
                    end if;
                end if;

                ---------------------------------------------------------------
                -- Registered read port (1-cycle latency)
                ---------------------------------------------------------------
                idx := safe_to_nat(unsigned(rd_id));
                rd_state_r <= waves(idx);

                -- Reconv empty for rd_id wave
                if sp(idx) = 0 then
                    reconv_empty_r <= '1';
                else
                    reconv_empty_r <= '0';
                end if;

            end if; -- not rst
        end if; -- rising_edge
    end process;

end architecture rtl;
