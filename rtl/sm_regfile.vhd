-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_regfile.vhd
-- Standard: VHDL-2008
-- SM register file: NUM_WAVES x NUM_REGS x NUM_LANES 32-bit words.
-- Single process with per-lane banks.
-- Two synchronous read ports, one write port with per-lane mask.
-- Pipeline: ST_DECODE registers addresses, BRAM output valid for ST_REG_READ.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_regfile is
    generic (
        NUM_LANES : positive := 16;
        NUM_REGS  : positive := 64;
        NUM_WAVES : positive := 16
    );
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;

        -- Read port A
        rd_wave_a  : in  std_logic_vector(3 downto 0);
        rd_idx_a   : in  std_logic_vector(5 downto 0);
        rd_data_a  : out std_logic_vector(NUM_LANES*32-1 downto 0);

        -- Read port B
        rd_wave_b  : in  std_logic_vector(3 downto 0);
        rd_idx_b   : in  std_logic_vector(5 downto 0);
        rd_data_b  : out std_logic_vector(NUM_LANES*32-1 downto 0);

        -- Write port
        wr_valid   : in  std_logic;
        wr_wave    : in  std_logic_vector(3 downto 0);
        wr_idx     : in  std_logic_vector(5 downto 0);
        wr_data    : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        wr_mask    : in  std_logic_vector(NUM_LANES-1 downto 0)
    );
end entity sm_regfile;

architecture rtl of sm_regfile is

    ---------------------------------------------------------------------------
    -- Per-lane bank: NUM_WAVES * NUM_REGS entries of 32-bit words.
    -- Bank N stores all (wave, reg) entries for lane N.
    -- Address = wave * NUM_REGS + reg.
    ---------------------------------------------------------------------------
    constant BANK_DEPTH : positive := NUM_WAVES * NUM_REGS;

    type bank_t is array (0 to BANK_DEPTH-1) of std_logic_vector(31 downto 0);
    type bank_array_t is array (0 to NUM_LANES-1) of bank_t;
    signal banks : bank_array_t := (others => (others => (others => '0')));

    -- Read address computation (combinational)
    signal rd_addr_a : natural range 0 to BANK_DEPTH-1;
    signal rd_addr_b : natural range 0 to BANK_DEPTH-1;
    signal wr_addr   : natural range 0 to BANK_DEPTH-1;

begin

    -- Address computation
    rd_addr_a <= safe_to_int(rd_wave_a) * NUM_REGS + safe_to_int(rd_idx_a);
    rd_addr_b <= safe_to_int(rd_wave_b) * NUM_REGS + safe_to_int(rd_idx_b);
    wr_addr   <= safe_to_int(wr_wave)   * NUM_REGS + safe_to_int(wr_idx);

    ---------------------------------------------------------------------------
    -- Single process for all lanes (avoids multi-driver issues)
    ---------------------------------------------------------------------------
    p_banks : process(clk)
    begin
        if rising_edge(clk) then
            for lane in 0 to NUM_LANES-1 loop
                -- Port A: unconditional sync read
                rd_data_a(lane*32+31 downto lane*32) <= banks(lane)(rd_addr_a);

                -- Port B: unconditional sync read
                rd_data_b(lane*32+31 downto lane*32) <= banks(lane)(rd_addr_b);

                -- Conditional write
                if wr_valid = '1' and wr_mask(lane) = '1' then
                    banks(lane)(wr_addr) <=
                        wr_data(lane*32+31 downto lane*32);
                end if;
            end loop;
        end if;
    end process;

end architecture rtl;
