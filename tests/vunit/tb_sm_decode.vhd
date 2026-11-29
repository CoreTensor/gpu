-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_decode.vhd
-- Standard: VHDL-2008
-- Testbench for GPU streaming multiprocessor instruction decoder

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_decode is
end entity tb_sm_decode;

architecture sim of tb_sm_decode is

    signal clk        : std_logic := '0';
    signal inst       : std_logic_vector(31 downto 0) := (others => '0');
    signal inst_valid : std_logic := '0';

    signal dec_valid  : std_logic;
    signal opc_class  : std_logic_vector(3 downto 0);
    signal alu_op     : std_logic_vector(7 downto 0);
    signal rd_idx     : std_logic_vector(5 downto 0);
    signal ra_idx     : std_logic_vector(5 downto 0);
    signal rb_idx     : std_logic_vector(5 downto 0);
    signal subop      : std_logic_vector(5 downto 0);
    signal imm12      : std_logic_vector(11 downto 0);
    signal imm18      : std_logic_vector(17 downto 0);
    signal is_imm     : std_logic;
    signal mem_op     : std_logic;
    signal is_store   : std_logic;
    signal branch_op  : std_logic;
    signal pred_op    : std_logic;
    signal sreg_op    : std_logic;
    signal shared_op  : std_logic;
    signal atomic_op  : std_logic;
    signal barrier_op : std_logic;
    signal fence_op   : std_logic;
    signal is_ret     : std_logic;
    signal illegal    : std_logic;

    -- Opcode class constants (mirror architecture-local constants in DUT)
    constant CLASS_ALU_R3  : std_logic_vector(3 downto 0) := x"0";
    constant CLASS_CMP     : std_logic_vector(3 downto 0) := x"1";
    constant CLASS_PRED    : std_logic_vector(3 downto 0) := x"2";
    constant CLASS_CTRL    : std_logic_vector(3 downto 0) := x"3";
    constant CLASS_MEM     : std_logic_vector(3 downto 0) := x"4";
    constant CLASS_SHARED  : std_logic_vector(3 downto 0) := x"5";
    constant CLASS_ATOMIC  : std_logic_vector(3 downto 0) := x"6";
    constant CLASS_SREG    : std_logic_vector(3 downto 0) := x"7";
    constant CLASS_ALU_IMM : std_logic_vector(3 downto 0) := x"8";
    constant CLASS_FLOAT     : std_logic_vector(3 downto 0) := x"9";
    constant CLASS_TEX       : std_logic_vector(3 downto 0) := x"A";
    constant CLASS_QUAD_SHFL : std_logic_vector(3 downto 0) := x"B";
    constant CLASS_INTERP    : std_logic_vector(3 downto 0) := x"C";
    constant CLASS_ILLEGAL   : std_logic_vector(3 downto 0) := x"F";

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Build an R3 instruction: subop(5:0) & rb(5:0) & ra(5:0) & rd(5:0) & opc(7:0)
    function make_r3(opc : std_logic_vector(7 downto 0);
                     rd, ra, rb : natural;
                     sop : natural := 0) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(sop, 6)) &
               std_logic_vector(to_unsigned(rb, 6)) &
               std_logic_vector(to_unsigned(ra, 6)) &
               std_logic_vector(to_unsigned(rd, 6)) &
               opc;
    end function;

    -- Build an Imm12 instruction: imm12(11:0) & ra(5:0) & rd(5:0) & opc(7:0)
    function make_imm12(opc : std_logic_vector(7 downto 0);
                        rd, ra : natural;
                        imm : integer) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(imm, 12)) &
               std_logic_vector(to_unsigned(ra, 6)) &
               std_logic_vector(to_unsigned(rd, 6)) &
               opc;
    end function;

    -- Build an Imm18 instruction: imm18(17:0) & cond(5:0) & opc(7:0)
    function make_imm18(opc : std_logic_vector(7 downto 0);
                        cond : natural;
                        imm : integer) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(imm, 18)) &
               std_logic_vector(to_unsigned(cond, 6)) &
               opc;
    end function;

begin

    clk <= not clk after 5 ns;

    dut : entity work.sm_decode
        port map (
            inst       => inst,
            inst_valid => inst_valid,
            dec_valid  => dec_valid,
            opc_class  => opc_class,
            alu_op     => alu_op,
            rd_idx     => rd_idx,
            ra_idx     => ra_idx,
            rb_idx     => rb_idx,
            subop      => subop,
            imm12      => imm12,
            imm18      => imm18,
            is_imm     => is_imm,
            mem_op     => mem_op,
            is_store   => is_store,
            branch_op  => branch_op,
            pred_op    => pred_op,
            sreg_op    => sreg_op,
            shared_op  => shared_op,
            atomic_op  => atomic_op,
            barrier_op => barrier_op,
            fence_op   => fence_op,
            is_ret     => is_ret,
            illegal    => illegal
        );

    -- Watchdog: 50us timeout
    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    stim : process
    begin
        -----------------------------------------------------------------
        -- Test 1: ADD r3,r1,r2 (R3 format)
        -----------------------------------------------------------------
        report "Test 1: ADD r3,r1,r2";
        inst       <= make_r3(ISA_ADD, rd => 3, ra => 1, rb => 2);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "ADD dec_valid");
        check(opc_class  = CLASS_ALU_R3,  "ADD opc_class");
        check(alu_op     = ISA_ADD,       "ADD alu_op");
        check(rd_idx     = std_logic_vector(to_unsigned(3, 6)), "ADD rd_idx");
        check(ra_idx     = std_logic_vector(to_unsigned(1, 6)), "ADD ra_idx");
        check(rb_idx     = std_logic_vector(to_unsigned(2, 6)), "ADD rb_idx");
        check(illegal    = '0',           "ADD illegal");

        -----------------------------------------------------------------
        -- Test 2: ADDI r5,r4,imm=42 (Imm12 format)
        -----------------------------------------------------------------
        report "Test 2: ADDI r5,r4,42";
        inst       <= make_imm12(ISA_ADDI, rd => 5, ra => 4, imm => 42);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "ADDI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "ADDI opc_class");
        check(alu_op     = ISA_ADDI,      "ADDI alu_op");
        check(rd_idx     = std_logic_vector(to_unsigned(5, 6)), "ADDI rd_idx");
        check(ra_idx     = std_logic_vector(to_unsigned(4, 6)), "ADDI ra_idx");
        check(imm12      = std_logic_vector(to_unsigned(42, 12)), "ADDI imm12");
        check(is_imm     = '1',           "ADDI is_imm");
        check(illegal    = '0',           "ADDI illegal");

        -----------------------------------------------------------------
        -- Test 3: CMP with subop=CMP_LT
        -----------------------------------------------------------------
        report "Test 3: CMP with CMP_LT";
        inst       <= make_r3(ISA_CMP, rd => 0, ra => 7, rb => 8, sop => 2);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "CMP dec_valid");
        check(opc_class  = CLASS_CMP, "CMP opc_class");
        check(subop      = "000010",  "CMP subop=CMP_LT");
        check(illegal    = '0',       "CMP illegal");

        -----------------------------------------------------------------
        -- Test 4: LDW r10,r5,offset=100 (memory load)
        -----------------------------------------------------------------
        report "Test 4: LDW r10,r5,100";
        inst       <= make_imm12(ISA_LDW, rd => 10, ra => 5, imm => 100);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "LDW dec_valid");
        check(opc_class  = CLASS_MEM, "LDW opc_class");
        check(mem_op     = '1',       "LDW mem_op");
        check(is_store   = '0',       "LDW is_store");
        check(is_imm     = '1',       "LDW is_imm");
        check(illegal    = '0',       "LDW illegal");

        -----------------------------------------------------------------
        -- Test 5: STW r10,r5,offset=200 (memory store)
        -----------------------------------------------------------------
        report "Test 5: STW r10,r5,200";
        inst       <= make_imm12(ISA_STW, rd => 10, ra => 5, imm => 200);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "STW dec_valid");
        check(opc_class  = CLASS_MEM, "STW opc_class");
        check(mem_op     = '1',       "STW mem_op");
        check(is_store   = '1',       "STW is_store");
        check(illegal    = '0',       "STW illegal");

        -----------------------------------------------------------------
        -- Test 6: BRA (branch)
        -----------------------------------------------------------------
        report "Test 6: BRA";
        inst       <= make_imm18(ISA_BRA, cond => 0, imm => 1024);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "BRA dec_valid");
        check(opc_class  = CLASS_CTRL, "BRA opc_class");
        check(branch_op  = '1',        "BRA branch_op");
        check(is_ret     = '0',        "BRA is_ret");
        check(illegal    = '0',        "BRA illegal");

        -----------------------------------------------------------------
        -- Test 7: RET
        -----------------------------------------------------------------
        report "Test 7: RET";
        inst       <= make_imm18(ISA_RET, cond => 0, imm => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "RET dec_valid");
        check(opc_class  = CLASS_CTRL, "RET opc_class");
        check(branch_op  = '1',        "RET branch_op");
        check(is_ret     = '1',        "RET is_ret");
        check(illegal    = '0',        "RET illegal");

        -----------------------------------------------------------------
        -- Test 8: SREG r0, lane_id
        -----------------------------------------------------------------
        report "Test 8: SREG r0,lane_id";
        inst       <= make_r3(ISA_SREG, rd => 0, ra => 0, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "SREG dec_valid");
        check(opc_class  = CLASS_SREG, "SREG opc_class");
        check(sreg_op    = '1',        "SREG sreg_op");
        check(illegal    = '0',        "SREG illegal");

        -----------------------------------------------------------------
        -- Test 9: PAND
        -----------------------------------------------------------------
        report "Test 9: PAND";
        inst       <= make_r3(ISA_PAND, rd => 0, ra => 1, rb => 2);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "PAND dec_valid");
        check(opc_class  = CLASS_PRED, "PAND opc_class");
        check(pred_op    = '1',        "PAND pred_op");
        check(illegal    = '0',        "PAND illegal");

        -----------------------------------------------------------------
        -- Test 10: BAR_WG
        -----------------------------------------------------------------
        report "Test 10: BAR_WG";
        inst       <= make_r3(ISA_BAR_WG, 0, 0, 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "BAR_WG dec_valid");
        check(opc_class  = CLASS_SHARED, "BAR_WG opc_class");
        check(shared_op  = '1',          "BAR_WG shared_op");
        check(barrier_op = '1',          "BAR_WG barrier_op");
        check(illegal    = '0',          "BAR_WG illegal");

        -----------------------------------------------------------------
        -- Test 11: ATOM_ADD
        -----------------------------------------------------------------
        report "Test 11: ATOM_ADD";
        inst       <= make_r3(ISA_ATOM_ADD, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "ATOM_ADD dec_valid");
        check(opc_class  = CLASS_ATOMIC,  "ATOM_ADD opc_class");
        check(atomic_op  = '1',           "ATOM_ADD atomic_op");
        check(illegal    = '0',           "ATOM_ADD illegal");

        -----------------------------------------------------------------
        -- Test 12: Invalid opcode (0xFF)
        -----------------------------------------------------------------
        report "Test 12: Invalid opcode 0xFF";
        inst       <= x"000000FF";
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',            "invalid dec_valid");
        check(illegal    = '1',            "invalid illegal");
        check(opc_class  = CLASS_ILLEGAL,  "invalid opc_class");

        -----------------------------------------------------------------
        -- Test 13: inst_valid=0
        -----------------------------------------------------------------
        report "Test 13: inst_valid=0";
        inst       <= make_r3(ISA_ADD, 1, 2, 3);
        inst_valid <= '0';
        wait for 1 ns;
        check(dec_valid = '0', "invalid inst dec_valid=0");

        -----------------------------------------------------------------
        -- Test 14: ISA_MOV (0x76) → CLASS_ALU_IMM, is_imm='1'
        -----------------------------------------------------------------
        report "Test 14: MOV (IMM18 format)";
        inst       <= make_imm18(ISA_MOV, cond => 5, imm => 1234);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "MOV dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "MOV opc_class");
        check(alu_op     = ISA_MOV,       "MOV alu_op");
        check(is_imm     = '1',           "MOV is_imm");
        check(illegal    = '0',           "MOV illegal");

        -----------------------------------------------------------------
        -- Test 15: ISA_FMIN (0x8F) → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 15: FMIN";
        inst       <= make_r3(ISA_FMIN, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FMIN dec_valid");
        check(opc_class  = CLASS_FLOAT,  "FMIN opc_class");
        check(illegal    = '0',          "FMIN illegal");

        -----------------------------------------------------------------
        -- Test 16: ISA_FMAX (0x90) → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 16: FMAX";
        inst       <= make_r3(ISA_FMAX, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FMAX dec_valid");
        check(opc_class  = CLASS_FLOAT,  "FMAX opc_class");
        check(illegal    = '0',          "FMAX illegal");

        -----------------------------------------------------------------
        -- Test 17: ISA_FSQRT (0x91) → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 17: FSQRT";
        inst       <= make_r3(ISA_FSQRT, rd => 1, ra => 2, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FSQRT dec_valid");
        check(opc_class  = CLASS_FLOAT,  "FSQRT opc_class");
        check(illegal    = '0',          "FSQRT illegal");

        -----------------------------------------------------------------
        -- Test 18: ISA_FRSQ (0x92) → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 18: FRSQ";
        inst       <= make_r3(ISA_FRSQ, rd => 1, ra => 2, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FRSQ dec_valid");
        check(opc_class  = CLASS_FLOAT,  "FRSQ opc_class");
        check(illegal    = '0',          "FRSQ illegal");

        -----------------------------------------------------------------
        -- Test 19: ISA_SUB → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 19: SUB";
        inst       <= make_r3(ISA_SUB, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "SUB dec_valid");
        check(opc_class  = CLASS_ALU_R3, "SUB opc_class");
        check(illegal    = '0',          "SUB illegal");

        -----------------------------------------------------------------
        -- Test 20: ISA_AND → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 20: AND";
        inst       <= make_r3(ISA_AND, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "AND dec_valid");
        check(opc_class  = CLASS_ALU_R3, "AND opc_class");
        check(illegal    = '0',          "AND illegal");

        -----------------------------------------------------------------
        -- Test 21: ISA_OR → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 21: OR";
        inst       <= make_r3(ISA_OR, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "OR dec_valid");
        check(opc_class  = CLASS_ALU_R3, "OR opc_class");
        check(illegal    = '0',          "OR illegal");

        -----------------------------------------------------------------
        -- Test 22: ISA_XOR → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 22: XOR";
        inst       <= make_r3(ISA_XOR, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "XOR dec_valid");
        check(opc_class  = CLASS_ALU_R3, "XOR opc_class");
        check(illegal    = '0',          "XOR illegal");

        -----------------------------------------------------------------
        -- Test 23: ISA_SHL → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 23: SHL";
        inst       <= make_r3(ISA_SHL, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "SHL dec_valid");
        check(opc_class  = CLASS_ALU_R3, "SHL opc_class");
        check(illegal    = '0',          "SHL illegal");

        -----------------------------------------------------------------
        -- Test 24: ISA_SHR → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 24: SHR";
        inst       <= make_r3(ISA_SHR, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "SHR dec_valid");
        check(opc_class  = CLASS_ALU_R3, "SHR opc_class");
        check(illegal    = '0',          "SHR illegal");

        -----------------------------------------------------------------
        -- Test 25: ISA_SAR → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 25: SAR";
        inst       <= make_r3(ISA_SAR, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "SAR dec_valid");
        check(opc_class  = CLASS_ALU_R3, "SAR opc_class");
        check(illegal    = '0',          "SAR illegal");

        -----------------------------------------------------------------
        -- Test 26: ISA_MIN → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 26: MIN";
        inst       <= make_r3(ISA_MIN, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "MIN dec_valid");
        check(opc_class  = CLASS_ALU_R3, "MIN opc_class");
        check(illegal    = '0',          "MIN illegal");

        -----------------------------------------------------------------
        -- Test 27: ISA_MAX → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 27: MAX";
        inst       <= make_r3(ISA_MAX, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "MAX dec_valid");
        check(opc_class  = CLASS_ALU_R3, "MAX opc_class");
        check(illegal    = '0',          "MAX illegal");

        -----------------------------------------------------------------
        -- Test 28: ISA_MINU → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 28: MINU";
        inst       <= make_r3(ISA_MINU, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "MINU dec_valid");
        check(opc_class  = CLASS_ALU_R3, "MINU opc_class");
        check(illegal    = '0',          "MINU illegal");

        -----------------------------------------------------------------
        -- Test 29: ISA_MAXU → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 29: MAXU";
        inst       <= make_r3(ISA_MAXU, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "MAXU dec_valid");
        check(opc_class  = CLASS_ALU_R3, "MAXU opc_class");
        check(illegal    = '0',          "MAXU illegal");

        -----------------------------------------------------------------
        -- Test 30: ISA_MUL_LO → CLASS_ALU_R3
        -----------------------------------------------------------------
        report "Test 30: MUL_LO";
        inst       <= make_r3(ISA_MUL_LO, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "MUL_LO dec_valid");
        check(opc_class  = CLASS_ALU_R3, "MUL_LO opc_class");
        check(illegal    = '0',          "MUL_LO illegal");

        -----------------------------------------------------------------
        -- Test 31: ISA_POR → CLASS_PRED
        -----------------------------------------------------------------
        report "Test 31: POR";
        inst       <= make_r3(ISA_POR, rd => 0, ra => 1, rb => 2);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "POR dec_valid");
        check(opc_class  = CLASS_PRED, "POR opc_class");
        check(pred_op    = '1',        "POR pred_op");
        check(illegal    = '0',        "POR illegal");

        -----------------------------------------------------------------
        -- Test 32: ISA_PXOR → CLASS_PRED
        -----------------------------------------------------------------
        report "Test 32: PXOR";
        inst       <= make_r3(ISA_PXOR, rd => 0, ra => 1, rb => 2);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "PXOR dec_valid");
        check(opc_class  = CLASS_PRED, "PXOR opc_class");
        check(pred_op    = '1',        "PXOR pred_op");
        check(illegal    = '0',        "PXOR illegal");

        -----------------------------------------------------------------
        -- Test 33: ISA_PNOT → CLASS_PRED
        -----------------------------------------------------------------
        report "Test 33: PNOT";
        inst       <= make_r3(ISA_PNOT, rd => 0, ra => 1, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "PNOT dec_valid");
        check(opc_class  = CLASS_PRED, "PNOT opc_class");
        check(pred_op    = '1',        "PNOT pred_op");
        check(illegal    = '0',        "PNOT illegal");

        -----------------------------------------------------------------
        -- Test 34: ISA_PMOV → CLASS_PRED
        -----------------------------------------------------------------
        report "Test 34: PMOV";
        inst       <= make_r3(ISA_PMOV, rd => 0, ra => 1, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "PMOV dec_valid");
        check(opc_class  = CLASS_PRED, "PMOV opc_class");
        check(pred_op    = '1',        "PMOV pred_op");
        check(illegal    = '0',        "PMOV illegal");

        -----------------------------------------------------------------
        -- Test 35: ISA_PBRA → CLASS_CTRL, branch_op
        -----------------------------------------------------------------
        report "Test 35: PBRA";
        inst       <= make_imm18(ISA_PBRA, cond => 1, imm => 512);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',        "PBRA dec_valid");
        check(opc_class  = CLASS_CTRL, "PBRA opc_class");
        check(branch_op  = '1',        "PBRA branch_op");
        check(illegal    = '0',        "PBRA illegal");

        -----------------------------------------------------------------
        -- Test 36: ISA_LDB → CLASS_MEM, mem_op, is_imm
        -----------------------------------------------------------------
        report "Test 36: LDB";
        inst       <= make_imm12(ISA_LDB, rd => 4, ra => 5, imm => 10);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "LDB dec_valid");
        check(opc_class  = CLASS_MEM, "LDB opc_class");
        check(mem_op     = '1',       "LDB mem_op");
        check(is_store   = '0',       "LDB is_store");
        check(is_imm     = '1',       "LDB is_imm");
        check(illegal    = '0',       "LDB illegal");

        -----------------------------------------------------------------
        -- Test 37: ISA_LDH → CLASS_MEM, mem_op, is_imm
        -----------------------------------------------------------------
        report "Test 37: LDH";
        inst       <= make_imm12(ISA_LDH, rd => 4, ra => 5, imm => 20);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "LDH dec_valid");
        check(opc_class  = CLASS_MEM, "LDH opc_class");
        check(mem_op     = '1',       "LDH mem_op");
        check(is_store   = '0',       "LDH is_store");
        check(is_imm     = '1',       "LDH is_imm");
        check(illegal    = '0',       "LDH illegal");

        -----------------------------------------------------------------
        -- Test 38: ISA_LDP → CLASS_MEM, mem_op, is_imm
        -----------------------------------------------------------------
        report "Test 38: LDP";
        inst       <= make_imm12(ISA_LDP, rd => 4, ra => 5, imm => 30);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "LDP dec_valid");
        check(opc_class  = CLASS_MEM, "LDP opc_class");
        check(mem_op     = '1',       "LDP mem_op");
        check(is_store   = '0',       "LDP is_store");
        check(is_imm     = '1',       "LDP is_imm");
        check(illegal    = '0',       "LDP illegal");

        -----------------------------------------------------------------
        -- Test 39: ISA_STB → CLASS_MEM, mem_op, is_store, is_imm
        -----------------------------------------------------------------
        report "Test 39: STB";
        inst       <= make_imm12(ISA_STB, rd => 4, ra => 5, imm => 40);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "STB dec_valid");
        check(opc_class  = CLASS_MEM, "STB opc_class");
        check(mem_op     = '1',       "STB mem_op");
        check(is_store   = '1',       "STB is_store");
        check(is_imm     = '1',       "STB is_imm");
        check(illegal    = '0',       "STB illegal");

        -----------------------------------------------------------------
        -- Test 40: ISA_STH → CLASS_MEM, mem_op, is_store, is_imm
        -----------------------------------------------------------------
        report "Test 40: STH";
        inst       <= make_imm12(ISA_STH, rd => 4, ra => 5, imm => 50);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "STH dec_valid");
        check(opc_class  = CLASS_MEM, "STH opc_class");
        check(mem_op     = '1',       "STH mem_op");
        check(is_store   = '1',       "STH is_store");
        check(is_imm     = '1',       "STH is_imm");
        check(illegal    = '0',       "STH illegal");

        -----------------------------------------------------------------
        -- Test 41: ISA_LDSW → CLASS_SHARED, shared_op
        -----------------------------------------------------------------
        report "Test 41: LDSW";
        inst       <= make_imm12(ISA_LDSW, rd => 2, ra => 3, imm => 64);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "LDSW dec_valid");
        check(opc_class  = CLASS_SHARED, "LDSW opc_class");
        check(shared_op  = '1',          "LDSW shared_op");
        check(is_store   = '0',          "LDSW is_store");
        check(illegal    = '0',          "LDSW illegal");

        -----------------------------------------------------------------
        -- Test 42: ISA_STSW → CLASS_SHARED, shared_op, is_store
        -----------------------------------------------------------------
        report "Test 42: STSW";
        inst       <= make_imm12(ISA_STSW, rd => 2, ra => 3, imm => 80);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "STSW dec_valid");
        check(opc_class  = CLASS_SHARED, "STSW opc_class");
        check(shared_op  = '1',          "STSW shared_op");
        check(is_store   = '1',          "STSW is_store");
        check(illegal    = '0',          "STSW illegal");

        -----------------------------------------------------------------
        -- Test 43: ISA_FENCE_WG → CLASS_SHARED, shared_op, fence_op
        -----------------------------------------------------------------
        report "Test 43: FENCE_WG";
        inst       <= make_r3(ISA_FENCE_WG, 0, 0, 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FENCE_WG dec_valid");
        check(opc_class  = CLASS_SHARED, "FENCE_WG opc_class");
        check(shared_op  = '1',          "FENCE_WG shared_op");
        check(fence_op   = '1',          "FENCE_WG fence_op");
        check(illegal    = '0',          "FENCE_WG illegal");

        -----------------------------------------------------------------
        -- Test 44: ISA_FENCE_DEV → CLASS_SHARED, shared_op, fence_op
        -----------------------------------------------------------------
        report "Test 44: FENCE_DEV";
        inst       <= make_r3(ISA_FENCE_DEV, 0, 0, 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "FENCE_DEV dec_valid");
        check(opc_class  = CLASS_SHARED, "FENCE_DEV opc_class");
        check(shared_op  = '1',          "FENCE_DEV shared_op");
        check(fence_op   = '1',          "FENCE_DEV fence_op");
        check(illegal    = '0',          "FENCE_DEV illegal");

        -----------------------------------------------------------------
        -- Test 45: ISA_ATOM_CAS → CLASS_ATOMIC, atomic_op
        -----------------------------------------------------------------
        report "Test 45: ATOM_CAS";
        inst       <= make_r3(ISA_ATOM_CAS, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "ATOM_CAS dec_valid");
        check(opc_class  = CLASS_ATOMIC, "ATOM_CAS opc_class");
        check(atomic_op  = '1',          "ATOM_CAS atomic_op");
        check(illegal    = '0',          "ATOM_CAS illegal");

        -----------------------------------------------------------------
        -- Test 46: ISA_ANDI → CLASS_ALU_IMM, is_imm
        -----------------------------------------------------------------
        report "Test 46: ANDI";
        inst       <= make_imm12(ISA_ANDI, rd => 5, ra => 4, imm => 255);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "ANDI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "ANDI opc_class");
        check(is_imm     = '1',           "ANDI is_imm");
        check(illegal    = '0',           "ANDI illegal");

        -----------------------------------------------------------------
        -- Test 47: ISA_ORI → CLASS_ALU_IMM, is_imm
        -----------------------------------------------------------------
        report "Test 47: ORI";
        inst       <= make_imm12(ISA_ORI, rd => 5, ra => 4, imm => 170);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "ORI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "ORI opc_class");
        check(is_imm     = '1',           "ORI is_imm");
        check(illegal    = '0',           "ORI illegal");

        -----------------------------------------------------------------
        -- Test 48: ISA_XORI → CLASS_ALU_IMM, is_imm
        -----------------------------------------------------------------
        report "Test 48: XORI";
        inst       <= make_imm12(ISA_XORI, rd => 5, ra => 4, imm => 85);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "XORI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "XORI opc_class");
        check(is_imm     = '1',           "XORI is_imm");
        check(illegal    = '0',           "XORI illegal");

        -----------------------------------------------------------------
        -- Test 49: ISA_SHLI → CLASS_ALU_IMM, is_imm
        -----------------------------------------------------------------
        report "Test 49: SHLI";
        inst       <= make_imm12(ISA_SHLI, rd => 5, ra => 4, imm => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "SHLI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "SHLI opc_class");
        check(is_imm     = '1',           "SHLI is_imm");
        check(illegal    = '0',           "SHLI illegal");

        -----------------------------------------------------------------
        -- Test 50: ISA_SHRI → CLASS_ALU_IMM, is_imm
        -----------------------------------------------------------------
        report "Test 50: SHRI";
        inst       <= make_imm12(ISA_SHRI, rd => 5, ra => 4, imm => 7);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',           "SHRI dec_valid");
        check(opc_class  = CLASS_ALU_IMM, "SHRI opc_class");
        check(is_imm     = '1',           "SHRI is_imm");
        check(illegal    = '0',           "SHRI illegal");

        -----------------------------------------------------------------
        -- Test 51: ISA_FADD → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 51: FADD";
        inst       <= make_r3(ISA_FADD, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "FADD dec_valid");
        check(opc_class  = CLASS_FLOAT, "FADD opc_class");
        check(illegal    = '0',         "FADD illegal");

        -----------------------------------------------------------------
        -- Test 52: ISA_FSUB → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 52: FSUB";
        inst       <= make_r3(ISA_FSUB, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "FSUB dec_valid");
        check(opc_class  = CLASS_FLOAT, "FSUB opc_class");
        check(illegal    = '0',         "FSUB illegal");

        -----------------------------------------------------------------
        -- Test 53: ISA_FMUL → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 53: FMUL";
        inst       <= make_r3(ISA_FMUL, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "FMUL dec_valid");
        check(opc_class  = CLASS_FLOAT, "FMUL opc_class");
        check(illegal    = '0',         "FMUL illegal");

        -----------------------------------------------------------------
        -- Test 54: ISA_FRCP → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 54: FRCP";
        inst       <= make_r3(ISA_FRCP, rd => 1, ra => 2, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "FRCP dec_valid");
        check(opc_class  = CLASS_FLOAT, "FRCP opc_class");
        check(illegal    = '0',         "FRCP illegal");

        -----------------------------------------------------------------
        -- Test 55: ISA_I2F → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 55: I2F";
        inst       <= make_r3(ISA_I2F, rd => 1, ra => 2, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "I2F dec_valid");
        check(opc_class  = CLASS_FLOAT, "I2F opc_class");
        check(illegal    = '0',         "I2F illegal");

        -----------------------------------------------------------------
        -- Test 56: ISA_F2I → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 56: F2I";
        inst       <= make_r3(ISA_F2I, rd => 1, ra => 2, rb => 0);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "F2I dec_valid");
        check(opc_class  = CLASS_FLOAT, "F2I opc_class");
        check(illegal    = '0',         "F2I illegal");

        -----------------------------------------------------------------
        -- Test 57: ISA_FCMP → CLASS_FLOAT
        -----------------------------------------------------------------
        report "Test 57: FCMP";
        inst       <= make_r3(ISA_FCMP, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',         "FCMP dec_valid");
        check(opc_class  = CLASS_FLOAT, "FCMP opc_class");
        check(illegal    = '0',         "FCMP illegal");

        -----------------------------------------------------------------
        -- Test 58: ISA_TEX → CLASS_TEX
        -----------------------------------------------------------------
        report "Test 58: TEX";
        inst       <= make_r3(ISA_TEX, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',       "TEX dec_valid");
        check(opc_class  = CLASS_TEX, "TEX opc_class");
        check(illegal    = '0',       "TEX illegal");

        -----------------------------------------------------------------
        -- Test 59: ISA_QUAD_SHFL → CLASS_QUAD_SHFL
        -----------------------------------------------------------------
        report "Test 59: QUAD_SHFL";
        inst       <= make_r3(ISA_QUAD_SHFL, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',             "QUAD_SHFL dec_valid");
        check(opc_class  = CLASS_QUAD_SHFL, "QUAD_SHFL opc_class");
        check(illegal    = '0',             "QUAD_SHFL illegal");

        -----------------------------------------------------------------
        -- Test 60: ISA_INTERP → CLASS_INTERP
        -----------------------------------------------------------------
        report "Test 60: INTERP";
        inst       <= make_r3(ISA_INTERP, rd => 1, ra => 2, rb => 3);
        inst_valid <= '1';
        wait for 1 ns;
        check(dec_valid  = '1',          "INTERP dec_valid");
        check(opc_class  = CLASS_INTERP, "INTERP opc_class");
        check(illegal    = '0',          "INTERP illegal");

        -----------------------------------------------------------------
        report "=== ALL SM_DECODE TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
