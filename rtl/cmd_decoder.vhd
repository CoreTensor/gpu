-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- cmd_decoder.vhd
-- Standard: VHDL-2008
-- Pure combinational command header decoder
-- Extracts fields from 32-bit header, validates opcode, checks engine match

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity cmd_decoder is
    port (
        header_word  : in  std_logic_vector(31 downto 0);
        engine_id    : in  std_logic_vector(7 downto 0);

        header       : out cmd_header_t;
        valid_opcode : out std_logic;
        engine_match : out std_logic
    );
end entity cmd_decoder;

architecture rtl of cmd_decoder is

    signal opc : std_logic_vector(7 downto 0);
    signal eng : std_logic_vector(7 downto 0);

begin

    -- Extract fields: [opcode:8 | engine:8 | len_dw:8 | flags:8]
    opc <= header_word(7 downto 0);
    eng <= header_word(15 downto 8);

    header.opcode <= opc;
    header.engine <= eng;
    header.len_dw <= header_word(23 downto 16);
    header.flags  <= header_word(31 downto 24);

    -- Opcode validity
    process(opc)
    begin
        case opc is
            when OPC_NOP             => valid_opcode <= '1';
            when OPC_WRITE_MMIO      => valid_opcode <= '1';
            when OPC_INDIRECT_BUFFER => valid_opcode <= '1';
            when OPC_SIGNAL_FENCE    => valid_opcode <= '1';
            when OPC_WAIT_FENCE      => valid_opcode <= '1';
            when OPC_DISPATCH        => valid_opcode <= '1';
            when OPC_COPY            => valid_opcode <= '1';
            when OPC_COPY_2D         => valid_opcode <= '1';
            when OPC_FILL            => valid_opcode <= '1';
            when OPC_TLB_INV         => valid_opcode <= '1';
            when OPC_BEGIN_RENDERPASS => valid_opcode <= '1';
            when OPC_DRAW            => valid_opcode <= '1';
            when OPC_END_RENDERPASS  => valid_opcode <= '1';
            when others              => valid_opcode <= '0';
        end case;
    end process;

    -- Engine match: command's engine field matches this streamer's engine
    -- NOP and INDIRECT_BUFFER are engine-agnostic (always match)
    engine_match <= '1' when eng = engine_id else
                    '1' when opc = OPC_NOP else
                    '1' when opc = OPC_INDIRECT_BUFFER else
                    '0';

end architecture rtl;
