-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_barrier.vhd
-- Standard: VHDL-2008
-- Workgroup barrier synchronization for SM compute lanes.
-- Counts arriving waves per workgroup; when all waves have arrived,
-- pulses release_valid so the wave scheduler can resume them.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_barrier is
    generic (
        MAX_WG : positive := 16
    );
    port (
        clk              : in  std_logic;
        rst              : in  std_logic;

        -- Barrier request (from a wave executing BAR.WG)
        bar_valid        : in  std_logic;
        bar_wg_id        : in  std_logic_vector(7 downto 0);
        bar_num_waves    : in  std_logic_vector(3 downto 0);

        -- Release output (pulse per released workgroup)
        release_valid    : out std_logic;
        release_wg_id    : out std_logic_vector(7 downto 0);

        -- Init/free workgroup tracking
        wg_init_valid    : in  std_logic;
        wg_init_id       : in  std_logic_vector(7 downto 0);
        wg_free_valid    : in  std_logic;
        wg_free_id       : in  std_logic_vector(7 downto 0)
    );
end entity sm_barrier;

architecture rtl of sm_barrier is

    type counter_array_t is array (0 to MAX_WG-1) of unsigned(3 downto 0);
    signal counters : counter_array_t := (others => (others => '0'));

begin

    proc_barrier : process(clk)
        variable idx : natural;
        variable nxt : unsigned(3 downto 0);
    begin
        if rising_edge(clk) then
            -- Default: deassert release pulse
            release_valid <= '0';

            if rst = '1' then
                counters      <= (others => (others => '0'));
                release_valid <= '0';
                release_wg_id <= (others => '0');
            else
                -- Init: reset counter for newly allocated workgroup
                if wg_init_valid = '1' then
                    idx := safe_to_int(wg_init_id);
                    if idx < MAX_WG then
                        counters(idx) <= (others => '0');
                    end if;
                end if;

                -- Free: clear counter for deallocated workgroup
                if wg_free_valid = '1' then
                    idx := safe_to_int(wg_free_id);
                    if idx < MAX_WG then
                        counters(idx) <= (others => '0');
                    end if;
                end if;

                -- Barrier arrival
                if bar_valid = '1' then
                    idx := safe_to_int(bar_wg_id);
                    if idx < MAX_WG then
                        nxt := counters(idx) + 1;
                        if nxt = unsigned(bar_num_waves) then
                            -- All waves arrived: pulse release, reset counter
                            release_valid <= '1';
                            release_wg_id <= bar_wg_id;
                            counters(idx) <= (others => '0');
                        else
                            counters(idx) <= nxt;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process proc_barrier;

end architecture rtl;
