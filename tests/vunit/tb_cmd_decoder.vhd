-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_cmd_decoder.vhd
-- Standard: VHDL-2008
-- Testbench for GPU command header decoder

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_cmd_decoder is
end entity tb_cmd_decoder;

architecture sim of tb_cmd_decoder is

    signal header_word  : std_logic_vector(31 downto 0) := (others => '0');
    signal engine_id    : std_logic_vector(7 downto 0)  := ENGINE_GFXC;
    signal header       : cmd_header_t;
    signal valid_opcode : std_logic;
    signal engine_match : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Build header word: [flags:8 | len_dw:8 | engine:8 | opcode:8]
    function make_hdr(opc : std_logic_vector(7 downto 0);
                      eng : std_logic_vector(7 downto 0);
                      len : natural;
                      flg : natural := 0)
        return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(flg, 8)) &
               std_logic_vector(to_unsigned(len, 8)) &
               eng & opc;
    end function;

begin

    dut : entity work.cmd_decoder
        port map (
            header_word  => header_word,
            engine_id    => engine_id,
            header       => header,
            valid_opcode => valid_opcode,
            engine_match => engine_match
        );

    stim : process
    begin
        -----------------------------------------------------------------
        -- Test: NOP decode
        -----------------------------------------------------------------
        report "Test: NOP decode";
        header_word <= make_hdr(OPC_NOP, ENGINE_GFXC, 1);
        engine_id   <= ENGINE_GFXC;
        wait for 1 ns;
        check(header.opcode = OPC_NOP, "NOP opcode");
        check(header.engine = ENGINE_GFXC, "NOP engine");
        check(header.len_dw = x"01", "NOP len_dw");
        check(valid_opcode = '1', "NOP valid");
        check(engine_match = '1', "NOP engine match");

        -----------------------------------------------------------------
        -- Test: NOP is engine-agnostic
        -----------------------------------------------------------------
        report "Test: NOP engine-agnostic";
        header_word <= make_hdr(OPC_NOP, ENGINE_COPY, 1);
        engine_id   <= ENGINE_GFXC;
        wait for 1 ns;
        check(engine_match = '1', "NOP always matches");

        -----------------------------------------------------------------
        -- Test: INDIRECT_BUFFER is engine-agnostic
        -----------------------------------------------------------------
        report "Test: INDIRECT_BUFFER engine-agnostic";
        header_word <= make_hdr(OPC_INDIRECT_BUFFER, ENGINE_ASYNC_C, 4);
        engine_id   <= ENGINE_COPY;
        wait for 1 ns;
        check(valid_opcode = '1', "IB valid");
        check(engine_match = '1', "IB always matches");
        check(header.len_dw = x"04", "IB len_dw");

        -----------------------------------------------------------------
        -- Test: DISPATCH on correct engine
        -----------------------------------------------------------------
        report "Test: DISPATCH engine match";
        header_word <= make_hdr(OPC_DISPATCH, ENGINE_GFXC, 8);
        engine_id   <= ENGINE_GFXC;
        wait for 1 ns;
        check(valid_opcode = '1', "DISPATCH valid");
        check(engine_match = '1', "DISPATCH matches GFXC");

        -----------------------------------------------------------------
        -- Test: DISPATCH on wrong engine
        -----------------------------------------------------------------
        report "Test: DISPATCH engine mismatch";
        header_word <= make_hdr(OPC_DISPATCH, ENGINE_GFXC, 8);
        engine_id   <= ENGINE_COPY;
        wait for 1 ns;
        check(valid_opcode = '1', "DISPATCH still valid opcode");
        check(engine_match = '0', "DISPATCH mismatches COPY");

        -----------------------------------------------------------------
        -- Test: All valid opcodes
        -----------------------------------------------------------------
        report "Test: All valid opcodes";
        engine_id <= ENGINE_GFXC;

        header_word <= make_hdr(OPC_WRITE_MMIO, ENGINE_GFXC, 3);
        wait for 1 ns;
        check(valid_opcode = '1', "WRITE_MMIO valid");

        header_word <= make_hdr(OPC_SIGNAL_FENCE, ENGINE_GFXC, 5);
        wait for 1 ns;
        check(valid_opcode = '1', "SIGNAL_FENCE valid");

        header_word <= make_hdr(OPC_WAIT_FENCE, ENGINE_GFXC, 5);
        wait for 1 ns;
        check(valid_opcode = '1', "WAIT_FENCE valid");

        header_word <= make_hdr(OPC_COPY, ENGINE_COPY, 6);
        wait for 1 ns;
        check(valid_opcode = '1', "COPY valid");

        header_word <= make_hdr(OPC_COPY_2D, ENGINE_COPY, 8);
        wait for 1 ns;
        check(valid_opcode = '1', "COPY_2D valid");

        header_word <= make_hdr(OPC_FILL, ENGINE_COPY, 5);
        wait for 1 ns;
        check(valid_opcode = '1', "FILL valid");

        header_word <= make_hdr(OPC_TLB_INV, ENGINE_GFXC, 2);
        wait for 1 ns;
        check(valid_opcode = '1', "TLB_INV valid");

        -----------------------------------------------------------------
        -- Test: Invalid opcodes
        -----------------------------------------------------------------
        report "Test: Invalid opcodes";
        header_word <= make_hdr(x"00", ENGINE_GFXC, 1);
        wait for 1 ns;
        check(valid_opcode = '0', "Opcode 0x00 invalid");

        header_word <= make_hdr(x"FF", ENGINE_GFXC, 1);
        wait for 1 ns;
        check(valid_opcode = '0', "Opcode 0xFF invalid");

        header_word <= make_hdr(x"04", ENGINE_GFXC, 1);
        wait for 1 ns;
        check(valid_opcode = '0', "Opcode 0x04 invalid (gap)");

        header_word <= make_hdr(x"12", ENGINE_GFXC, 1);
        wait for 1 ns;
        check(valid_opcode = '0', "Opcode 0x12 invalid (gap)");

        -----------------------------------------------------------------
        -- Test: Flags extraction
        -----------------------------------------------------------------
        report "Test: Flags extraction";
        header_word <= make_hdr(OPC_NOP, ENGINE_GFXC, 1, 16#A5#);
        wait for 1 ns;
        check(header.flags = x"A5", "Flags byte extraction");

        -----------------------------------------------------------------
        report "=== ALL CMD DECODER TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
