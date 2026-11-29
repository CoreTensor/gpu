-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_doorbells.vhd
-- Standard: VHDL-2008
-- Doorbell register file: 32 queue slots
-- Each doorbell write carries a sequence number; generates 1-cycle update pulse.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity gpu_doorbells is
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;

        -- Write interface (from BAR0 address decode)
        db_addr   : in  std_logic_vector(4 downto 0);   -- queue ID (0..31)
        db_wdata  : in  std_logic_vector(31 downto 0);  -- sequence number
        db_wen    : in  std_logic;

        -- Per-queue outputs
        db_seq    : out slv32_array_t(0 to GPU_TOTAL_QUEUES - 1);
        db_update : out std_logic_vector(GPU_TOTAL_QUEUES - 1 downto 0)
    );
end entity gpu_doorbells;

architecture rtl of gpu_doorbells is

    signal seq_regs : slv32_array_t(0 to GPU_TOTAL_QUEUES - 1) :=
        (others => (others => '0'));

begin

    db_seq <= seq_regs;

    process(clk)
        variable idx : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                seq_regs  <= (others => (others => '0'));
                db_update <= (others => '0');
            else
                -- Default: clear all update pulses
                db_update <= (others => '0');

                if db_wen = '1' then
                    idx := to_integer(unsigned(db_addr));
                    if idx < GPU_TOTAL_QUEUES then
                        seq_regs(idx) <= db_wdata;
                        db_update(idx) <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
