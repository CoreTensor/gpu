-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_decode.vhd
-- Standard: VHDL-2008
-- Combinational instruction decoder for GPU streaming multiprocessor
-- Decodes ISA instructions into opcode class, register indices, immediates,
-- and operation-type flags for downstream pipeline stages.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_decode is
    port (
        -- Input
        inst       : in  std_logic_vector(31 downto 0);
        inst_valid : in  std_logic;

        -- Decoded outputs
        dec_valid  : out std_logic;
        opc_class  : out std_logic_vector(3 downto 0);
        alu_op     : out std_logic_vector(7 downto 0);
        rd_idx     : out std_logic_vector(5 downto 0);
        ra_idx     : out std_logic_vector(5 downto 0);
        rb_idx     : out std_logic_vector(5 downto 0);
        subop      : out std_logic_vector(5 downto 0);
        imm12      : out std_logic_vector(11 downto 0);
        imm18      : out std_logic_vector(17 downto 0);
        is_imm     : out std_logic;
        mem_op     : out std_logic;
        is_store   : out std_logic;
        branch_op  : out std_logic;
        pred_op    : out std_logic;
        sreg_op    : out std_logic;
        shared_op  : out std_logic;
        atomic_op  : out std_logic;
        barrier_op : out std_logic;
        fence_op   : out std_logic;
        is_ret     : out std_logic;
        illegal    : out std_logic
    );
end entity sm_decode;

architecture rtl of sm_decode is

    -- Opcode class constants
    constant CLASS_ALU_R3    : std_logic_vector(3 downto 0) := x"0";
    constant CLASS_CMP       : std_logic_vector(3 downto 0) := x"1";
    constant CLASS_PRED      : std_logic_vector(3 downto 0) := x"2";
    constant CLASS_CTRL      : std_logic_vector(3 downto 0) := x"3";
    constant CLASS_MEM       : std_logic_vector(3 downto 0) := x"4";
    constant CLASS_SHARED    : std_logic_vector(3 downto 0) := x"5";
    constant CLASS_ATOMIC    : std_logic_vector(3 downto 0) := x"6";
    constant CLASS_SREG      : std_logic_vector(3 downto 0) := x"7";
    constant CLASS_ALU_IMM   : std_logic_vector(3 downto 0) := x"8";
    constant CLASS_FLOAT     : std_logic_vector(3 downto 0) := x"9";
    constant CLASS_TEX       : std_logic_vector(3 downto 0) := x"A";
    constant CLASS_QUAD_SHFL : std_logic_vector(3 downto 0) := x"B";
    constant CLASS_INTERP    : std_logic_vector(3 downto 0) := x"C";
    constant CLASS_ILLEGAL   : std_logic_vector(3 downto 0) := x"F";

begin

    p_decode : process(inst, inst_valid)
        variable opcode : std_logic_vector(7 downto 0);
    begin
        -- Extract opcode
        opcode := inst(7 downto 0);

        -- Always extract all fields regardless of format
        rd_idx  <= inst(13 downto 8);
        ra_idx  <= inst(19 downto 14);
        rb_idx  <= inst(25 downto 20);
        subop   <= inst(31 downto 26);
        imm12   <= inst(31 downto 20);
        imm18   <= inst(31 downto 14);
        alu_op  <= opcode;

        -- Default all flags to '0'
        is_imm     <= '0';
        mem_op     <= '0';
        is_store   <= '0';
        branch_op  <= '0';
        pred_op    <= '0';
        sreg_op    <= '0';
        shared_op  <= '0';
        atomic_op  <= '0';
        barrier_op <= '0';
        fence_op   <= '0';
        is_ret     <= '0';
        illegal    <= '1';
        opc_class  <= CLASS_ILLEGAL;
        dec_valid  <= '0';

        if inst_valid = '0' then
            -- Invalid instruction: keep defaults, dec_valid already '0'
            null;
        else
            dec_valid <= '1';

            case opcode is
                -- ALU R3: ISA_ADD(0x01) .. ISA_MUL_LO(0x0D)
                when ISA_ADD | ISA_SUB | ISA_AND | ISA_OR  |
                     ISA_XOR | ISA_SHL | ISA_SHR | ISA_SAR |
                     ISA_MIN | ISA_MAX | ISA_MINU | ISA_MAXU |
                     ISA_MUL_LO =>
                    opc_class <= CLASS_ALU_R3;
                    illegal   <= '0';

                -- Compare
                when ISA_CMP =>
                    opc_class <= CLASS_CMP;
                    illegal   <= '0';

                -- Predicate operations
                when ISA_PAND | ISA_POR | ISA_PXOR |
                     ISA_PNOT | ISA_PMOV =>
                    opc_class <= CLASS_PRED;
                    pred_op   <= '1';
                    illegal   <= '0';

                -- Branch / control
                when ISA_BRA | ISA_PBRA =>
                    opc_class <= CLASS_CTRL;
                    branch_op <= '1';
                    illegal   <= '0';

                when ISA_RET =>
                    opc_class <= CLASS_CTRL;
                    branch_op <= '1';
                    is_ret    <= '1';
                    illegal   <= '0';

                -- Memory loads (descriptor-based, imm12 format)
                when ISA_LDW | ISA_LDB | ISA_LDH | ISA_LDP =>
                    opc_class <= CLASS_MEM;
                    mem_op    <= '1';
                    is_imm    <= '1';
                    illegal   <= '0';

                -- Memory stores (descriptor-based, imm12 format)
                when ISA_STW | ISA_STB | ISA_STH =>
                    opc_class <= CLASS_MEM;
                    mem_op    <= '1';
                    is_imm    <= '1';
                    is_store  <= '1';
                    illegal   <= '0';

                -- Shared memory load
                when ISA_LDSW =>
                    opc_class <= CLASS_SHARED;
                    shared_op <= '1';
                    illegal   <= '0';

                -- Shared memory store
                when ISA_STSW =>
                    opc_class  <= CLASS_SHARED;
                    shared_op  <= '1';
                    is_store   <= '1';
                    illegal    <= '0';

                -- Workgroup barrier
                when ISA_BAR_WG =>
                    opc_class  <= CLASS_SHARED;
                    shared_op  <= '1';
                    barrier_op <= '1';
                    illegal    <= '0';

                -- Fences
                when ISA_FENCE_WG | ISA_FENCE_DEV =>
                    opc_class <= CLASS_SHARED;
                    shared_op <= '1';
                    fence_op  <= '1';
                    illegal   <= '0';

                -- Atomics
                when ISA_ATOM_ADD | ISA_ATOM_CAS =>
                    opc_class <= CLASS_ATOMIC;
                    atomic_op <= '1';
                    illegal   <= '0';

                -- Special register read
                when ISA_SREG =>
                    opc_class <= CLASS_SREG;
                    sreg_op   <= '1';
                    illegal   <= '0';

                -- Immediate ALU: ISA_ADDI(0x70) .. ISA_SHRI(0x75), ISA_MOV(0x76)
                when ISA_ADDI | ISA_ANDI | ISA_ORI |
                     ISA_XORI | ISA_SHLI | ISA_SHRI |
                     ISA_MOV =>
                    opc_class <= CLASS_ALU_IMM;
                    is_imm    <= '1';
                    illegal   <= '0';

                -- Float ALU: single-cycle (FADD..F2I), FCMP, FMIN/FMAX
                when ISA_FADD | ISA_FSUB | ISA_FMUL |
                     ISA_I2F | ISA_F2I |
                     ISA_FMIN | ISA_FMAX =>
                    opc_class <= CLASS_FLOAT;
                    illegal   <= '0';

                when ISA_FRCP | ISA_FSQRT | ISA_FRSQ =>
                    opc_class <= CLASS_FLOAT;
                    illegal   <= '0';

                when ISA_FCMP =>
                    opc_class <= CLASS_FLOAT;
                    illegal   <= '0';

                -- Texture sample
                when ISA_TEX =>
                    opc_class <= CLASS_TEX;
                    illegal   <= '0';

                -- Quad shuffle
                when ISA_QUAD_SHFL =>
                    opc_class <= CLASS_QUAD_SHFL;
                    illegal   <= '0';

                -- Interpolation
                when ISA_INTERP =>
                    opc_class <= CLASS_INTERP;
                    illegal   <= '0';

                -- Unrecognized opcode
                when others =>
                    null;  -- keep defaults: CLASS_ILLEGAL, illegal='1'
            end case;
        end if;
    end process p_decode;

end architecture rtl;
