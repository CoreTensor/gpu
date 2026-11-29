-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_scheduler.vhd
-- Standard: VHDL-2008
-- Round-robin wave scheduler: selects the next ready wave for execution.
-- A wave is ready when valid='1', barrier_wait='0', scoreboard=0.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_scheduler is
    generic (
        NUM_WAVES : positive := 16
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Wave state read interface (summary of all waves)
        wave_valid      : in  std_logic_vector(NUM_WAVES-1 downto 0);
        wave_barrier    : in  std_logic_vector(NUM_WAVES-1 downto 0);
        wave_sb_zero    : in  std_logic_vector(NUM_WAVES-1 downto 0);  -- '1' if scoreboard==0
        wave_pcs        : in  std_logic_vector(NUM_WAVES*32-1 downto 0); -- packed PCs

        -- Issue output
        issue_valid  : out std_logic;
        issue_id     : out std_logic_vector(3 downto 0);
        issue_pc     : out std_logic_vector(31 downto 0);
        issue_ack    : in  std_logic;  -- consumer acknowledges issue

        -- Wave completion notification
        wave_done_valid : in  std_logic;
        wave_done_id    : in  std_logic_vector(3 downto 0);

        -- Status
        idle         : out std_logic   -- no ready waves
    );
end entity sm_scheduler;

architecture rtl of sm_scheduler is

    type sch_state_t is (
        SCH_IDLE,
        SCH_ISSUE
    );

    signal state       : sch_state_t := SCH_IDLE;
    signal last_issued : unsigned(3 downto 0) := (others => '0');

    -- Latched issue
    signal issue_id_r  : std_logic_vector(3 downto 0) := (others => '0');
    signal issue_pc_r  : std_logic_vector(31 downto 0) := (others => '0');

    -- Ready mask (combinational)
    signal ready_mask  : std_logic_vector(NUM_WAVES-1 downto 0);

begin

    ---------------------------------------------------------------------------
    -- Ready mask: wave is ready if valid, not waiting on barrier, scoreboard=0
    ---------------------------------------------------------------------------
    gen_ready : for i in 0 to NUM_WAVES-1 generate
        ready_mask(i) <= wave_valid(i) and (not wave_barrier(i)) and wave_sb_zero(i);
    end generate gen_ready;

    ---------------------------------------------------------------------------
    -- Main clocked process
    ---------------------------------------------------------------------------
    process(clk)
        variable scan_idx   : integer range 0 to NUM_WAVES-1;
        variable found      : boolean;
        variable found_id   : integer range 0 to NUM_WAVES-1;
        variable pc_base    : integer;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= SCH_IDLE;
                last_issued  <= (others => '0');
                issue_valid  <= '0';
                issue_id     <= (others => '0');
                issue_pc     <= (others => '0');
                issue_id_r   <= (others => '0');
                issue_pc_r   <= (others => '0');
                idle         <= '1';
            else
                case state is
                    -------------------------------------------------------
                    -- SCH_IDLE: scan for next ready wave (round-robin)
                    -------------------------------------------------------
                    when SCH_IDLE =>
                        issue_valid <= '0';
                        found := false;
                        found_id := 0;

                        -- Round-robin scan starting from last_issued+1
                        for i in 0 to NUM_WAVES-1 loop
                            scan_idx := (to_integer(last_issued) + 1 + i) mod NUM_WAVES;
                            if ready_mask(scan_idx) = '1' and not found then
                                found    := true;
                                found_id := scan_idx;
                            end if;
                        end loop;

                        if found then
                            -- Latch selected wave, transition to issue
                            pc_base    := found_id * 32;
                            issue_id_r <= std_logic_vector(to_unsigned(found_id, 4));
                            issue_pc_r <= wave_pcs(pc_base + 31 downto pc_base);

                            issue_valid <= '1';
                            issue_id    <= std_logic_vector(to_unsigned(found_id, 4));
                            issue_pc    <= wave_pcs(pc_base + 31 downto pc_base);
                            idle        <= '0';
                            state       <= SCH_ISSUE;
                        else
                            idle <= '1';
                        end if;

                    -------------------------------------------------------
                    -- SCH_ISSUE: hold issue outputs, wait for ack
                    -------------------------------------------------------
                    when SCH_ISSUE =>
                        issue_valid <= '1';
                        issue_id    <= issue_id_r;
                        issue_pc    <= issue_pc_r;

                        if issue_ack = '1' then
                            last_issued <= unsigned(issue_id_r);
                            issue_valid <= '0';
                            idle        <= '0';
                            state       <= SCH_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
