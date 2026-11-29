-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_attr_buffer.vhd
-- Standard: VHDL-2008
-- Per-SM attribute buffer for fragment shader interpolation.
-- Dual-port SRAM: 3 vertices x 32 floats (varyings) = 96 x 32-bit entries.
-- Port A: write (from frag_dispatch DMA fill), clk-sync.
-- Port B: read (from SM for INTERP instruction).
-- Also stores 32-entry interpolation mode register (2 bits per varying:
-- SMOOTH/FLAT/NOPERSPECTIVE).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.safe_numeric_pkg.all;

entity gfx_attr_buffer is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;

        -- Write port (from frag_dispatch DMA fill)
        wr_valid      : in  std_logic;
        wr_addr       : in  std_logic_vector(6 downto 0); -- 0..95
        wr_data       : in  std_logic_vector(31 downto 0);

        -- Read port (from SM for INTERP instruction)
        rd_addr       : in  std_logic_vector(6 downto 0); -- 0..95
        rd_data       : out std_logic_vector(31 downto 0);

        -- Interpolation mode write
        mode_wr_valid : in  std_logic;
        mode_wr_idx   : in  std_logic_vector(4 downto 0); -- 0..31
        mode_wr_data  : in  std_logic_vector(1 downto 0);

        -- Interpolation mode read
        mode_rd_idx   : in  std_logic_vector(4 downto 0); -- 0..31
        mode_rd_data  : out std_logic_vector(1 downto 0)
    );
end entity gfx_attr_buffer;

architecture rtl of gfx_attr_buffer is

    -- 3 vertices x 32 varyings = 96 entries
    constant ATTR_DEPTH : positive := 96;

    type attr_mem_t is array (0 to ATTR_DEPTH - 1) of std_logic_vector(31 downto 0);
    signal attr_mem : attr_mem_t := (others => (others => '0'));

    -- 32 interpolation mode registers (2 bits each)
    constant MODE_COUNT : positive := 32;
    type mode_mem_t is array (0 to MODE_COUNT - 1) of std_logic_vector(1 downto 0);
    signal mode_mem : mode_mem_t := (others => (others => '0'));

begin

    -- Write port (port A): synchronous write
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                null; -- memory retains init values through reset
            else
                if wr_valid = '1' then
                    attr_mem(safe_to_nat(unsigned(wr_addr))) <= wr_data;
                end if;
            end if;
        end if;
    end process;

    -- Read port (port B): synchronous read, 1-cycle latency
    process(clk)
    begin
        if rising_edge(clk) then
            rd_data <= attr_mem(safe_to_nat(unsigned(rd_addr)));
        end if;
    end process;

    -- Mode register write
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                mode_mem <= (others => (others => '0'));
            else
                if mode_wr_valid = '1' then
                    mode_mem(safe_to_nat(unsigned(mode_wr_idx))) <= mode_wr_data;
                end if;
            end if;
        end if;
    end process;

    -- Mode register read: synchronous, 1-cycle latency
    process(clk)
    begin
        if rising_edge(clk) then
            mode_rd_data <= mode_mem(safe_to_nat(unsigned(mode_rd_idx)));
        end if;
    end process;

end architecture rtl;
