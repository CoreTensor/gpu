-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_alu.vhd
-- Standard: VHDL-2008
-- NUM_LANES-lane SIMD ALU for GPU SM.
-- Integer: combinational per-lane (single cycle).
-- Float: shared single-lane unit with lane serialization (multi-cycle).
-- G_ENABLE_FLOAT gates all float hardware for FPGA area optimization.
-- NR (Newton-Raphson) steps decomposed: one fp32_mul or fp32_addsub per cycle.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.safe_numeric_pkg.all;

entity sm_alu is
    generic (
        NUM_LANES      : positive := 16;
        G_ENABLE_FLOAT : boolean := true
    );
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;

        -- Operation select
        alu_op     : in  std_logic_vector(7 downto 0);
        subop      : in  std_logic_vector(5 downto 0);
        is_imm     : in  std_logic;
        imm12      : in  std_logic_vector(11 downto 0);

        -- Data inputs (packed: lane0 in bits 31:0, lane1 in 63:32, etc.)
        a_data     : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        b_data     : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        exec_mask  : in  std_logic_vector(NUM_LANES-1 downto 0);

        -- Results
        result     : out std_logic_vector(NUM_LANES*32-1 downto 0);
        cmp_result : out std_logic_vector(NUM_LANES-1 downto 0);

        -- Float multi-cycle interface (all float ops)
        float_start : in  std_logic;
        float_done  : out std_logic;
        float_result: out std_logic_vector(NUM_LANES*32-1 downto 0);
        float_cmp   : out std_logic_vector(NUM_LANES-1 downto 0)
    );
end entity sm_alu;

architecture rtl of sm_alu is

    ---------------------------------------------------------------------------
    -- FP32 constants
    ---------------------------------------------------------------------------
    constant FP32_ZERO    : std_logic_vector(31 downto 0) := x"00000000";
    constant FP32_ONE     : std_logic_vector(31 downto 0) := x"3F800000";
    constant FP32_TWO     : std_logic_vector(31 downto 0) := x"40000000";
    constant FP32_THREE   : std_logic_vector(31 downto 0) := x"40400000";
    constant FP32_HALF    : std_logic_vector(31 downto 0) := x"3F000000";
    constant FP32_INF_POS : std_logic_vector(31 downto 0) := x"7F800000";
    constant FP32_NAN     : std_logic_vector(31 downto 0) := x"7FC00000"; -- quiet NaN

    -- FRCP LUT: 256 entries, 8-bit mantissa seeds for 1/x approximation.
    -- Entry i: seed_mant = round((256-i)*256 / (256+i)), clamped to [0,255].
    -- For input x = 1+i/256, seed mantissa gives (1+seed/256) approx 2/(1+i/256).
    type frcp_lut_t is array (0 to 255) of unsigned(7 downto 0);

    constant FRCP_LUT : frcp_lut_t := (
        x"FF", x"FE", x"FC", x"FA", x"F8", x"F6", x"F4", x"F2",
        x"F0", x"EF", x"ED", x"EB", x"E9", x"E7", x"E5", x"E4",
        x"E2", x"E0", x"DE", x"DD", x"DB", x"D9", x"D7", x"D6",
        x"D4", x"D2", x"D1", x"CF", x"CE", x"CC", x"CA", x"C9",
        x"C7", x"C6", x"C4", x"C2", x"C1", x"BF", x"BE", x"BC",
        x"BB", x"B9", x"B8", x"B6", x"B5", x"B3", x"B2", x"B1",
        x"AF", x"AE", x"AC", x"AB", x"AA", x"A8", x"A7", x"A5",
        x"A4", x"A3", x"A1", x"A0", x"9F", x"9D", x"9C", x"9B",
        x"9A", x"98", x"97", x"96", x"95", x"93", x"92", x"91",
        x"90", x"8E", x"8D", x"8C", x"8B", x"8A", x"88", x"87",
        x"86", x"85", x"84", x"83", x"82", x"80", x"7F", x"7E",
        x"7D", x"7C", x"7B", x"7A", x"79", x"78", x"76", x"75",
        x"74", x"73", x"72", x"71", x"70", x"6F", x"6E", x"6D",
        x"6C", x"6B", x"6A", x"69", x"68", x"67", x"66", x"65",
        x"64", x"63", x"62", x"61", x"60", x"5F", x"5E", x"5E",
        x"5D", x"5C", x"5B", x"5A", x"59", x"58", x"57", x"56",
        x"55", x"54", x"54", x"53", x"52", x"51", x"50", x"4F",
        x"4E", x"4E", x"4D", x"4C", x"4B", x"4A", x"49", x"49",
        x"48", x"47", x"46", x"45", x"44", x"44", x"43", x"42",
        x"41", x"40", x"40", x"3F", x"3E", x"3D", x"3D", x"3C",
        x"3B", x"3A", x"3A", x"39", x"38", x"37", x"37", x"36",
        x"35", x"34", x"34", x"33", x"32", x"32", x"31", x"30",
        x"2F", x"2F", x"2E", x"2D", x"2D", x"2C", x"2B", x"2B",
        x"2A", x"29", x"29", x"28", x"27", x"27", x"26", x"25",
        x"25", x"24", x"23", x"23", x"22", x"21", x"21", x"20",
        x"1F", x"1F", x"1E", x"1E", x"1D", x"1C", x"1C", x"1B",
        x"1A", x"1A", x"19", x"19", x"18", x"17", x"17", x"16",
        x"16", x"15", x"15", x"14", x"13", x"13", x"12", x"12",
        x"11", x"10", x"10", x"0F", x"0F", x"0E", x"0E", x"0D",
        x"0D", x"0C", x"0B", x"0B", x"0A", x"0A", x"09", x"09",
        x"08", x"08", x"07", x"07", x"06", x"06", x"05", x"05",
        x"04", x"04", x"03", x"03", x"02", x"02", x"01", x"01"
    );

    -- FRSQ LUT: two 256-entry tables, 8-bit mantissa seeds for 1/sqrt(x).
    -- Selected by exponent parity (E = biased_exp - 127):
    --   E odd  (biased_exp even): seed = sqrt(2)/sqrt(1+i/256), rexp=(381-exp)>>1
    --   E even (biased_exp odd):  seed = 2/sqrt(1+i/256),       rexp=(379-exp)>>1
    type frsq_lut_t is array (0 to 255) of unsigned(7 downto 0);

    -- E-odd table: seed_mant = round(256*(sqrt(2)/sqrt(1+i/256) - 1))
    constant FRSQ_LUT_ODD : frsq_lut_t := (
        x"6A", x"69", x"69", x"68", x"67", x"67", x"66", x"65",
        x"65", x"64", x"63", x"63", x"62", x"61", x"61", x"60",
        x"5F", x"5F", x"5E", x"5D", x"5D", x"5C", x"5B", x"5B",
        x"5A", x"5A", x"59", x"58", x"58", x"57", x"57", x"56",
        x"55", x"55", x"54", x"54", x"53", x"52", x"52", x"51",
        x"51", x"50", x"50", x"4F", x"4E", x"4E", x"4D", x"4D",
        x"4C", x"4C", x"4B", x"4B", x"4A", x"4A", x"49", x"48",
        x"48", x"47", x"47", x"46", x"46", x"45", x"45", x"44",
        x"44", x"43", x"43", x"42", x"42", x"41", x"41", x"40",
        x"40", x"3F", x"3F", x"3E", x"3E", x"3D", x"3D", x"3C",
        x"3C", x"3C", x"3B", x"3B", x"3A", x"3A", x"39", x"39",
        x"38", x"38", x"37", x"37", x"37", x"36", x"36", x"35",
        x"35", x"34", x"34", x"33", x"33", x"33", x"32", x"32",
        x"31", x"31", x"30", x"30", x"30", x"2F", x"2F", x"2E",
        x"2E", x"2E", x"2D", x"2D", x"2C", x"2C", x"2C", x"2B",
        x"2B", x"2A", x"2A", x"2A", x"29", x"29", x"28", x"28",
        x"28", x"27", x"27", x"26", x"26", x"26", x"25", x"25",
        x"25", x"24", x"24", x"23", x"23", x"23", x"22", x"22",
        x"22", x"21", x"21", x"21", x"20", x"20", x"1F", x"1F",
        x"1F", x"1E", x"1E", x"1E", x"1D", x"1D", x"1D", x"1C",
        x"1C", x"1C", x"1B", x"1B", x"1B", x"1A", x"1A", x"1A",
        x"19", x"19", x"19", x"18", x"18", x"18", x"17", x"17",
        x"17", x"16", x"16", x"16", x"15", x"15", x"15", x"14",
        x"14", x"14", x"14", x"13", x"13", x"13", x"12", x"12",
        x"12", x"11", x"11", x"11", x"10", x"10", x"10", x"10",
        x"0F", x"0F", x"0F", x"0E", x"0E", x"0E", x"0D", x"0D",
        x"0D", x"0D", x"0C", x"0C", x"0C", x"0B", x"0B", x"0B",
        x"0B", x"0A", x"0A", x"0A", x"0A", x"09", x"09", x"09",
        x"08", x"08", x"08", x"08", x"07", x"07", x"07", x"06",
        x"06", x"06", x"06", x"05", x"05", x"05", x"05", x"04",
        x"04", x"04", x"04", x"03", x"03", x"03", x"03", x"02",
        x"02", x"02", x"02", x"01", x"01", x"01", x"01", x"00"
    );

    -- E-even table: seed_mant = min(255, round(256*(2/sqrt(1+i/256) - 1)))
    constant FRSQ_LUT_EVEN : frsq_lut_t := (
        x"FF", x"FF", x"FE", x"FD", x"FC", x"FB", x"FA", x"F9",
        x"F8", x"F7", x"F6", x"F5", x"F4", x"F3", x"F3", x"F2",
        x"F1", x"F0", x"EF", x"EE", x"ED", x"EC", x"EB", x"EA",
        x"EA", x"E9", x"E8", x"E7", x"E6", x"E5", x"E4", x"E4",
        x"E3", x"E2", x"E1", x"E0", x"DF", x"DF", x"DE", x"DD",
        x"DC", x"DB", x"DB", x"DA", x"D9", x"D8", x"D7", x"D7",
        x"D6", x"D5", x"D4", x"D4", x"D3", x"D2", x"D1", x"D1",
        x"D0", x"CF", x"CE", x"CE", x"CD", x"CC", x"CB", x"CB",
        x"CA", x"C9", x"C9", x"C8", x"C7", x"C6", x"C6", x"C5",
        x"C4", x"C4", x"C3", x"C2", x"C2", x"C1", x"C0", x"C0",
        x"BF", x"BE", x"BE", x"BD", x"BC", x"BC", x"BB", x"BA",
        x"BA", x"B9", x"B8", x"B8", x"B7", x"B7", x"B6", x"B5",
        x"B5", x"B4", x"B3", x"B3", x"B2", x"B2", x"B1", x"B0",
        x"B0", x"AF", x"AF", x"AE", x"AD", x"AD", x"AC", x"AC",
        x"AB", x"AA", x"AA", x"A9", x"A9", x"A8", x"A8", x"A7",
        x"A6", x"A6", x"A5", x"A5", x"A4", x"A4", x"A3", x"A3",
        x"A2", x"A2", x"A1", x"A0", x"A0", x"9F", x"9F", x"9E",
        x"9E", x"9D", x"9D", x"9C", x"9C", x"9B", x"9B", x"9A",
        x"9A", x"99", x"99", x"98", x"98", x"97", x"97", x"96",
        x"96", x"95", x"95", x"94", x"94", x"93", x"93", x"92",
        x"92", x"91", x"91", x"90", x"90", x"8F", x"8F", x"8E",
        x"8E", x"8D", x"8D", x"8C", x"8C", x"8C", x"8B", x"8B",
        x"8A", x"8A", x"89", x"89", x"88", x"88", x"87", x"87",
        x"87", x"86", x"86", x"85", x"85", x"84", x"84", x"83",
        x"83", x"83", x"82", x"82", x"81", x"81", x"80", x"80",
        x"80", x"7F", x"7F", x"7E", x"7E", x"7E", x"7D", x"7D",
        x"7C", x"7C", x"7B", x"7B", x"7B", x"7A", x"7A", x"79",
        x"79", x"79", x"78", x"78", x"77", x"77", x"77", x"76",
        x"76", x"76", x"75", x"75", x"74", x"74", x"74", x"73",
        x"73", x"72", x"72", x"72", x"71", x"71", x"71", x"70",
        x"70", x"6F", x"6F", x"6F", x"6E", x"6E", x"6E", x"6D",
        x"6D", x"6D", x"6C", x"6C", x"6B", x"6B", x"6B", x"6A"
    );

    ---------------------------------------------------------------------------
    -- FP32 helper functions
    ---------------------------------------------------------------------------

    function fp32_is_denorm(v : std_logic_vector(31 downto 0)) return boolean is
    begin
        return v(30 downto 23) = x"00" and v(22 downto 0) /= (22 downto 0 => '0');
    end function;

    function fp32_is_nan(v : std_logic_vector(31 downto 0)) return boolean is
    begin
        return v(30 downto 23) = "11111111" and v(22 downto 0) /= (22 downto 0 => '0');
    end function;

    function fp32_is_inf(v : std_logic_vector(31 downto 0)) return boolean is
    begin
        return v(30 downto 23) = "11111111" and v(22 downto 0) = (22 downto 0 => '0');
    end function;

    function fp32_is_zero(v : std_logic_vector(31 downto 0)) return boolean is
    begin
        return v(30 downto 23) = x"00" and v(22 downto 0) = (22 downto 0 => '0');
    end function;

    function fp32_ftz(v : std_logic_vector(31 downto 0)) return std_logic_vector is
    begin
        if fp32_is_denorm(v) then
            return v(31) & (30 downto 0 => '0');
        end if;
        return v;
    end function;

    function fp32_addsub(a, b : std_logic_vector(31 downto 0);
                         do_sub : boolean) return std_logic_vector is
        variable fa, fb : std_logic_vector(31 downto 0);
        variable sa, sb : std_logic;
        variable ea, eb : unsigned(8 downto 0);
        variable ma, mb : unsigned(24 downto 0);
        variable ediff  : unsigned(8 downto 0);
        variable er     : unsigned(8 downto 0);
        variable mr     : unsigned(24 downto 0);
        variable sr     : std_logic;
        variable res    : std_logic_vector(31 downto 0);
        variable eff_sub: boolean;
        variable ts     : std_logic;
        variable te     : unsigned(8 downto 0);
        variable tm     : unsigned(24 downto 0);
    begin
        fa := fp32_ftz(a);
        fb := fp32_ftz(b);
        if fp32_is_nan(fa) or fp32_is_nan(fb) then return FP32_NAN; end if;
        sa := fa(31); sb := fb(31);
        if do_sub then sb := not sb; end if;
        if fp32_is_inf(fa) and fp32_is_inf(fb) then
            if sa /= sb then return FP32_NAN;
            else return sa & fa(30 downto 0); end if;
        end if;
        if fp32_is_inf(fa) then return sa & fa(30 downto 0); end if;
        if fp32_is_inf(fb) then return sb & fb(30 downto 0); end if;
        ea := resize(unsigned(fa(30 downto 23)), 9);
        eb := resize(unsigned(fb(30 downto 23)), 9);
        ma := "0" & "1" & unsigned(fa(22 downto 0));
        mb := "0" & "1" & unsigned(fb(22 downto 0));
        if ea = 0 then ma := (others => '0'); end if;
        if eb = 0 then mb := (others => '0'); end if;
        if eb > ea then
            ts := sa; sa := sb; sb := ts;
            te := ea; ea := eb; eb := te;
            tm := ma; ma := mb; mb := tm;
        end if;
        ediff := ea - eb;
        if ediff > 24 then ediff := to_unsigned(24, 9); end if;
        mb := shift_right(mb, safe_to_nat(ediff));
        er := ea;
        eff_sub := sa /= sb;
        if eff_sub then
            if ma >= mb then mr := ma - mb; sr := sa;
            else mr := mb - ma; sr := sb; end if;
        else
            mr := ma + mb;
            if mr(24) = '1' then mr := shift_right(mr, 1); er := er + 1; end if;
            sr := sa;
        end if;
        if mr = 0 then return x"00000000"; end if;
        for norm_i in 0 to 24 loop
            exit when mr(23) = '1' or er = 0;
            mr := shift_left(mr, 1); er := er - 1;
        end loop;
        if er >= 255 then return sr & "11111110" & (22 downto 0 => '1'); end if;
        res := sr & std_logic_vector(er(7 downto 0)) & std_logic_vector(mr(22 downto 0));
        return fp32_ftz(res);
    end function;

    function fp32_mul(a, b : std_logic_vector(31 downto 0)) return std_logic_vector is
        variable fa, fb : std_logic_vector(31 downto 0);
        variable sr : std_logic;
        variable ea, eb, er : unsigned(8 downto 0);
        variable ma, mb : unsigned(23 downto 0);
        variable prod : unsigned(47 downto 0);
        variable mr : unsigned(22 downto 0);
        variable res : std_logic_vector(31 downto 0);
    begin
        fa := fp32_ftz(a); fb := fp32_ftz(b);
        if fp32_is_nan(fa) or fp32_is_nan(fb) then return FP32_NAN; end if;
        sr := fa(31) xor fb(31);
        if fp32_is_inf(fa) or fp32_is_inf(fb) then
            if fp32_is_zero(fa) or fp32_is_zero(fb) then return FP32_NAN; end if;
            return sr & FP32_INF_POS(30 downto 0);
        end if;
        if fp32_is_zero(fa) or fp32_is_zero(fb) then return sr & (30 downto 0 => '0'); end if;
        ea := resize(unsigned(fa(30 downto 23)), 9);
        eb := resize(unsigned(fb(30 downto 23)), 9);
        ma := "1" & unsigned(fa(22 downto 0));
        mb := "1" & unsigned(fb(22 downto 0));
        prod := ma * mb;
        er := ea + eb - 127;
        if prod(47) = '1' then mr := unsigned(prod(46 downto 24)); er := er + 1;
        else mr := unsigned(prod(45 downto 23)); end if;
        if er(8) = '1' or er = 0 then return sr & (30 downto 0 => '0'); end if;
        if er >= 255 then return sr & "11111110" & (22 downto 0 => '1'); end if;
        res := sr & std_logic_vector(er(7 downto 0)) & std_logic_vector(mr);
        return fp32_ftz(res);
    end function;

    function fp32_i2f(v : std_logic_vector(31 downto 0)) return std_logic_vector is
        variable sign : std_logic;
        variable mag  : unsigned(31 downto 0);
        variable exp  : unsigned(7 downto 0);
        variable mant : unsigned(23 downto 0);
        variable shift_cnt : natural;
    begin
        if v = x"00000000" then return FP32_ZERO; end if;
        sign := v(31);
        if sign = '1' then mag := unsigned(not v) + 1; else mag := unsigned(v); end if;
        shift_cnt := 0;
        for i in 31 downto 0 loop
            if mag(i) = '1' then shift_cnt := i; exit; end if;
        end loop;
        exp := to_unsigned(127 + shift_cnt, 8);
        if shift_cnt >= 24 then
            mant := resize(shift_right(mag, shift_cnt - 23)(22 downto 0), 24);
        elsif shift_cnt > 0 then
            mant := resize(shift_left(mag, 23 - shift_cnt)(22 downto 0), 24);
        else
            mant := (others => '0');
        end if;
        return sign & std_logic_vector(exp) & std_logic_vector(mant(22 downto 0));
    end function;

    function fp32_f2i(v : std_logic_vector(31 downto 0)) return std_logic_vector is
        variable fv   : std_logic_vector(31 downto 0);
        variable sign : std_logic;
        variable exp  : unsigned(7 downto 0);
        variable mant : unsigned(23 downto 0);
        variable shift_amt : integer;
        variable mag  : unsigned(31 downto 0);
        variable res : signed(31 downto 0);
    begin
        fv := fp32_ftz(v);
        if fp32_is_nan(fv) then return x"00000000"; end if;
        sign := fv(31); exp := unsigned(fv(30 downto 23));
        mant := "1" & unsigned(fv(22 downto 0));
        if fp32_is_inf(fv) then
            if sign = '1' then return x"80000000"; else return x"7FFFFFFF"; end if;
        end if;
        if exp < 127 then return x"00000000"; end if;
        shift_amt := safe_to_nat(exp) - 127;
        if shift_amt >= 31 then
            if sign = '1' then return x"80000000"; else return x"7FFFFFFF"; end if;
        end if;
        if shift_amt >= 23 then
            mag := shift_left(resize(mant, 32), shift_amt - 23);
        else
            mag := resize(shift_right(mant, 23 - shift_amt), 32);
        end if;
        if sign = '1' then res := -signed(mag); else res := signed(mag); end if;
        return std_logic_vector(res);
    end function;

    function fp32_fcmp(a, b : std_logic_vector(31 downto 0);
                       sub : std_logic_vector(5 downto 0)) return std_logic is
        variable fa, fb : std_logic_vector(31 downto 0);
        variable a_nan, b_nan : boolean;
        variable ai, bi : signed(31 downto 0);
    begin
        fa := fp32_ftz(a); fb := fp32_ftz(b);
        a_nan := fp32_is_nan(fa); b_nan := fp32_is_nan(fb);
        if a_nan or b_nan then
            if sub = CMP_NE then return '1'; else return '0'; end if;
        end if;
        ai := signed(fa); bi := signed(fb);
        if ai(31) = '1' then ai := -ai; ai(31) := '1'; end if;
        if bi(31) = '1' then bi := -bi; bi(31) := '1'; end if;
        case sub is
            when CMP_EQ  => if ai = bi then return '1'; end if;
            when CMP_NE  => if ai /= bi then return '1'; end if;
            when CMP_LT  => if ai < bi then return '1'; end if;
            when CMP_GE  => if ai >= bi then return '1'; end if;
            when CMP_LE  => if ai <= bi then return '1'; end if;
            when CMP_GT  => if ai > bi then return '1'; end if;
            when others   => null;
        end case;
        return '0';
    end function;

    function frcp_seed(v : std_logic_vector(31 downto 0)) return std_logic_vector is
        variable fv   : std_logic_vector(31 downto 0);
        variable sign : std_logic;
        variable exp  : unsigned(7 downto 0);
        variable idx  : unsigned(7 downto 0);
        variable seed_mant : unsigned(7 downto 0);
        variable rexp : unsigned(7 downto 0);
    begin
        fv := fp32_ftz(v); sign := fv(31); exp := unsigned(fv(30 downto 23));
        if fp32_is_nan(fv) then return FP32_NAN; end if;
        if fp32_is_inf(fv) then return sign & (30 downto 0 => '0'); end if;
        if fp32_is_zero(fv) then return sign & FP32_INF_POS(30 downto 0); end if;
        rexp := to_unsigned(253, 8) - exp;
        idx := unsigned(fv(22 downto 15));
        seed_mant := FRCP_LUT(safe_to_nat(idx));
        return sign & std_logic_vector(rexp) & std_logic_vector(seed_mant) & (14 downto 0 => '0');
    end function;

    function frsq_seed(v : std_logic_vector(31 downto 0)) return std_logic_vector is
        variable fv   : std_logic_vector(31 downto 0);
        variable sign : std_logic;
        variable exp  : unsigned(7 downto 0);
        variable idx  : unsigned(7 downto 0);
        variable seed_mant : unsigned(7 downto 0);
        variable rexp : unsigned(8 downto 0);
    begin
        fv := fp32_ftz(v); sign := fv(31);
        if fp32_is_nan(fv) or sign = '1' then return FP32_NAN; end if;
        if fp32_is_inf(fv) then return FP32_ZERO; end if;
        if fp32_is_zero(fv) then return FP32_INF_POS; end if;
        exp := unsigned(fv(30 downto 23));
        idx := unsigned(fv(22 downto 15));
        if exp(0) = '1' then
            seed_mant := FRSQ_LUT_EVEN(safe_to_nat(idx));
            rexp := resize(to_unsigned(379, 9) - resize(exp, 9), 9);
        else
            seed_mant := FRSQ_LUT_ODD(safe_to_nat(idx));
            rexp := resize(to_unsigned(381, 9) - resize(exp, 9), 9);
        end if;
        rexp := shift_right(rexp, 1);
        return '0' & std_logic_vector(rexp(7 downto 0)) &
               std_logic_vector(seed_mant) & (14 downto 0 => '0');
    end function;

    ---------------------------------------------------------------------------
    -- Float unit state machine signals
    ---------------------------------------------------------------------------
    type fp_state_t is (
        FP_IDLE,
        FP_FIND_LANE,
        FP_EXEC_SIMPLE,    -- single-cycle: FADD/FSUB/FMUL/I2F/F2I/FCMP/FMIN/FMAX
        FP_SEED,           -- LUT seed for FRCP/FRSQ/FSQRT
        FP_NR_MUL1,       -- NR step: x*y (FRCP) or y*y (FRSQ)
        FP_NR_MUL2,       -- NR step: x*t (FRSQ only)
        FP_NR_SUB,        -- NR step: K - t (K=2 FRCP, K=3 FRSQ)
        FP_NR_HALF,       -- NR step: t * 0.5 (FRSQ only)
        FP_NR_FINAL,      -- NR step: y * t
        FP_NR_CHECK,      -- check iteration count
        FP_SQRT_MUL,      -- FSQRT: x * rsqrt(x)
        FP_NEXT_LANE,     -- advance to next lane
        FP_DONE
    );

    signal fp_state      : fp_state_t := FP_IDLE;
    signal fp_lane_idx   : natural range 0 to NUM_LANES := 0;
    signal fp_op         : std_logic_vector(7 downto 0) := (others => '0');
    signal fp_subop_r    : std_logic_vector(5 downto 0) := (others => '0');
    signal fp_exec       : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal fp_a_lat      : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal fp_b_lat      : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal fp_results    : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal fp_cmp_results: std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal fp_lane_a     : std_logic_vector(31 downto 0) := (others => '0');
    signal fp_lane_b     : std_logic_vector(31 downto 0) := (others => '0');
    signal fp_lane_x     : std_logic_vector(31 downto 0) := (others => '0');
    signal fp_lane_y     : std_logic_vector(31 downto 0) := (others => '0');
    signal fp_temp       : std_logic_vector(31 downto 0) := (others => '0');
    signal fp_nr_iter    : natural range 0 to 2 := 0;
    signal fp_is_rsq     : boolean := false;

begin

    ---------------------------------------------------------------------------
    -- Combinational ALU (integer ops only)
    -- Float ops output zeros; real float results come from float_result port.
    ---------------------------------------------------------------------------
    p_alu : process(alu_op, subop, is_imm, imm12, a_data, b_data, exec_mask)
        variable a_val    : std_logic_vector(31 downto 0);
        variable b_val    : std_logic_vector(31 downto 0);
        variable r_val    : std_logic_vector(31 downto 0);
        variable cmp_bit  : std_logic;
        variable shamt    : natural range 0 to 31;
        variable imm_ext  : std_logic_vector(31 downto 0);
        variable mul_full : std_logic_vector(63 downto 0);
        variable src_lane : natural range 0 to NUM_LANES-1;
        variable quad_base: natural;
    begin
        imm_ext := (31 downto 12 => imm12(11)) & imm12;

        for i in 0 to NUM_LANES-1 loop
            a_val := a_data(i*32+31 downto i*32);
            b_val := b_data(i*32+31 downto i*32);

            if is_imm = '1' then
                b_val := imm_ext;
            end if;

            r_val   := (others => '0');
            cmp_bit := '0';

            if exec_mask(i) = '0' then
                r_val   := (others => '0');
                cmp_bit := '0';
            else
                shamt := safe_to_nat(unsigned(b_val(4 downto 0)));

                case alu_op is
                    when ISA_ADD | ISA_ADDI =>
                        r_val := std_logic_vector(unsigned(a_val) + unsigned(b_val));

                    when ISA_SUB =>
                        r_val := std_logic_vector(unsigned(a_val) - unsigned(b_val));

                    when ISA_AND | ISA_ANDI =>
                        r_val := a_val and b_val;

                    when ISA_OR | ISA_ORI =>
                        r_val := a_val or b_val;

                    when ISA_XOR | ISA_XORI =>
                        r_val := a_val xor b_val;

                    when ISA_SHL | ISA_SHLI =>
                        r_val := std_logic_vector(shift_left(unsigned(a_val), shamt));

                    when ISA_SHR | ISA_SHRI =>
                        r_val := std_logic_vector(shift_right(unsigned(a_val), shamt));

                    when ISA_SAR =>
                        r_val := std_logic_vector(shift_right(signed(a_val), shamt));

                    when ISA_MIN =>
                        if signed(a_val) < signed(b_val) then r_val := a_val;
                        else r_val := b_val; end if;

                    when ISA_MAX =>
                        if signed(a_val) > signed(b_val) then r_val := a_val;
                        else r_val := b_val; end if;

                    when ISA_MINU =>
                        if unsigned(a_val) < unsigned(b_val) then r_val := a_val;
                        else r_val := b_val; end if;

                    when ISA_MAXU =>
                        if unsigned(a_val) > unsigned(b_val) then r_val := a_val;
                        else r_val := b_val; end if;

                    when ISA_MUL_LO =>
                        mul_full := std_logic_vector(unsigned(a_val) * unsigned(b_val));
                        r_val := mul_full(31 downto 0);

                    when ISA_CMP =>
                        r_val := (others => '0');
                        case subop is
                            when CMP_EQ  => if a_val = b_val then cmp_bit := '1'; end if;
                            when CMP_NE  => if a_val /= b_val then cmp_bit := '1'; end if;
                            when CMP_LT  => if signed(a_val) < signed(b_val) then cmp_bit := '1'; end if;
                            when CMP_GE  => if signed(a_val) >= signed(b_val) then cmp_bit := '1'; end if;
                            when CMP_LE  => if signed(a_val) <= signed(b_val) then cmp_bit := '1'; end if;
                            when CMP_GT  => if signed(a_val) > signed(b_val) then cmp_bit := '1'; end if;
                            when CMP_LTU => if unsigned(a_val) < unsigned(b_val) then cmp_bit := '1'; end if;
                            when CMP_GEU => if unsigned(a_val) >= unsigned(b_val) then cmp_bit := '1'; end if;
                            when others  => cmp_bit := '0';
                        end case;

                    when ISA_MOV =>
                        r_val := a_val;

                    -- QUAD_SHFL: lane permutation within 4-lane groups
                    when ISA_QUAD_SHFL =>
                        quad_base := (i / 4) * 4;
                        if subop(0) = '0' then
                            src_lane := quad_base + ((i mod 4) / 2) * 2 + (1 - (i mod 2));
                        else
                            if (i mod 4) < 2 then
                                src_lane := quad_base + (i mod 4) + 2;
                            else
                                src_lane := quad_base + (i mod 4) - 2;
                            end if;
                        end if;
                        r_val := (others => '0');
                        for k in 0 to NUM_LANES-1 loop
                            if src_lane = k then
                                r_val := a_data(k*32+31 downto k*32);
                            end if;
                        end loop;

                    -- Float ops: zeros (real result from float unit)
                    when ISA_FADD | ISA_FSUB | ISA_FMUL | ISA_I2F | ISA_F2I |
                         ISA_FMIN | ISA_FMAX | ISA_FCMP |
                         ISA_FRCP | ISA_FSQRT | ISA_FRSQ =>
                        r_val := (others => '0');

                    when others =>
                        r_val := (others => '0');
                end case;
            end if;

            result(i*32+31 downto i*32) <= r_val;
            cmp_result(i)               <= cmp_bit;
        end loop;
    end process p_alu;

    ---------------------------------------------------------------------------
    -- Float unit: shared single-lane, multi-cycle with lane serialization.
    -- One fp32_mul + one fp32_addsub instance, reused across all lanes/steps.
    ---------------------------------------------------------------------------
    g_float : if G_ENABLE_FLOAT generate

        float_result <= fp_results;
        float_cmp    <= fp_cmp_results;

        p_float : process(clk)
            -- Shared operands: muxed by state, one function call each
            variable v_mul_a, v_mul_b : std_logic_vector(31 downto 0);
            variable v_mul_out        : std_logic_vector(31 downto 0);
            variable v_add_a, v_add_b : std_logic_vector(31 downto 0);
            variable v_do_sub         : boolean;
            variable v_add_out        : std_logic_vector(31 downto 0);
            -- Simple-op results
            variable v_i2f_out        : std_logic_vector(31 downto 0);
            variable v_f2i_out        : std_logic_vector(31 downto 0);
            variable v_cmp_subop      : std_logic_vector(5 downto 0);
            variable v_cmp_out        : std_logic;
            variable v_lane_result    : std_logic_vector(31 downto 0);
            -- Lane scanning
            variable v_next_lane      : natural range 0 to NUM_LANES;
        begin
            if rising_edge(clk) then
                if rst = '1' then
                    fp_state       <= FP_IDLE;
                    fp_lane_idx    <= 0;
                    fp_op          <= (others => '0');
                    fp_subop_r     <= (others => '0');
                    fp_exec        <= (others => '0');
                    fp_a_lat       <= (others => '0');
                    fp_b_lat       <= (others => '0');
                    fp_results     <= (others => '0');
                    fp_cmp_results <= (others => '0');
                    fp_lane_a      <= (others => '0');
                    fp_lane_b      <= (others => '0');
                    fp_lane_x      <= (others => '0');
                    fp_lane_y      <= (others => '0');
                    fp_temp        <= (others => '0');
                    fp_nr_iter     <= 0;
                    fp_is_rsq      <= false;
                    float_done     <= '0';
                else
                    float_done <= '0';

                    -----------------------------------------------------------
                    -- Shared mul operand mux (ONE fp32_mul instance)
                    -----------------------------------------------------------
                    v_mul_a := (others => '0');
                    v_mul_b := (others => '0');
                    case fp_state is
                        when FP_EXEC_SIMPLE =>
                            v_mul_a := fp_lane_a;
                            v_mul_b := fp_lane_b;
                        when FP_NR_MUL1 =>
                            if fp_is_rsq then
                                v_mul_a := fp_lane_y;
                                v_mul_b := fp_lane_y;
                            else
                                v_mul_a := fp_lane_x;
                                v_mul_b := fp_lane_y;
                            end if;
                        when FP_NR_MUL2 =>
                            v_mul_a := fp_lane_x;
                            v_mul_b := fp_temp;
                        when FP_NR_HALF =>
                            v_mul_a := fp_temp;
                            v_mul_b := FP32_HALF;
                        when FP_NR_FINAL =>
                            v_mul_a := fp_lane_y;
                            v_mul_b := fp_temp;
                        when FP_SQRT_MUL =>
                            v_mul_a := fp_lane_x;
                            v_mul_b := fp_lane_y;
                        when others =>
                            null;
                    end case;
                    v_mul_out := fp32_mul(v_mul_a, v_mul_b);

                    -----------------------------------------------------------
                    -- Shared addsub operand mux (ONE fp32_addsub instance)
                    -----------------------------------------------------------
                    v_add_a := (others => '0');
                    v_add_b := (others => '0');
                    v_do_sub := false;
                    case fp_state is
                        when FP_EXEC_SIMPLE =>
                            v_add_a := fp_lane_a;
                            v_add_b := fp_lane_b;
                            v_do_sub := (fp_op = ISA_FSUB);
                        when FP_NR_SUB =>
                            if fp_is_rsq then
                                v_add_a := FP32_THREE;
                            else
                                v_add_a := FP32_TWO;
                            end if;
                            v_add_b := fp_temp;
                            v_do_sub := true;
                        when others =>
                            null;
                    end case;
                    v_add_out := fp32_addsub(v_add_a, v_add_b, v_do_sub);

                    -----------------------------------------------------------
                    -- Simple-op helpers (one instance each)
                    -----------------------------------------------------------
                    v_i2f_out := fp32_i2f(fp_lane_a);
                    v_f2i_out := fp32_f2i(fp_lane_a);

                    -- Mux fcmp subop for FMIN/FMAX
                    if fp_op = ISA_FMIN then
                        v_cmp_subop := CMP_LT;
                    elsif fp_op = ISA_FMAX then
                        v_cmp_subop := CMP_GT;
                    else
                        v_cmp_subop := fp_subop_r;
                    end if;
                    v_cmp_out := fp32_fcmp(fp_lane_a, fp_lane_b, v_cmp_subop);

                    -----------------------------------------------------------
                    -- Float FSM
                    -----------------------------------------------------------
                    case fp_state is

                        when FP_IDLE =>
                            if float_start = '1' then
                                fp_op      <= alu_op;
                                fp_subop_r <= subop;
                                fp_exec    <= exec_mask;
                                fp_a_lat   <= a_data;
                                fp_b_lat   <= b_data;
                                fp_lane_idx <= 0;
                                fp_results     <= (others => '0');
                                fp_cmp_results <= (others => '0');
                                fp_state   <= FP_FIND_LANE;
                            end if;

                        when FP_FIND_LANE =>
                            v_next_lane := NUM_LANES;
                            for k in 0 to NUM_LANES-1 loop
                                if k >= fp_lane_idx and fp_exec(k) = '1' then
                                    v_next_lane := k;
                                    exit;
                                end if;
                            end loop;

                            if v_next_lane >= NUM_LANES then
                                fp_state <= FP_DONE;
                            else
                                fp_lane_idx <= v_next_lane;
                                -- Extract lane operands via for-loop mux
                                for k in 0 to NUM_LANES-1 loop
                                    if k = v_next_lane then
                                        fp_lane_a <= fp_a_lat(k*32+31 downto k*32);
                                        fp_lane_b <= fp_b_lat(k*32+31 downto k*32);
                                    end if;
                                end loop;
                                if fp_op = ISA_FRCP or fp_op = ISA_FSQRT or
                                   fp_op = ISA_FRSQ then
                                    fp_state <= FP_SEED;
                                else
                                    fp_state <= FP_EXEC_SIMPLE;
                                end if;
                            end if;

                        when FP_EXEC_SIMPLE =>
                            v_lane_result := (others => '0');
                            case fp_op is
                                when ISA_FADD | ISA_FSUB =>
                                    v_lane_result := v_add_out;
                                when ISA_FMUL =>
                                    v_lane_result := v_mul_out;
                                when ISA_I2F =>
                                    v_lane_result := v_i2f_out;
                                when ISA_F2I =>
                                    v_lane_result := v_f2i_out;
                                when ISA_FMIN =>
                                    if fp32_is_nan(fp_lane_a) and fp32_is_nan(fp_lane_b) then
                                        v_lane_result := FP32_NAN;
                                    elsif fp32_is_nan(fp_lane_a) then
                                        v_lane_result := fp_lane_b;
                                    elsif fp32_is_nan(fp_lane_b) then
                                        v_lane_result := fp_lane_a;
                                    elsif v_cmp_out = '1' then
                                        v_lane_result := fp_lane_a;
                                    else
                                        v_lane_result := fp_lane_b;
                                    end if;
                                when ISA_FMAX =>
                                    if fp32_is_nan(fp_lane_a) and fp32_is_nan(fp_lane_b) then
                                        v_lane_result := FP32_NAN;
                                    elsif fp32_is_nan(fp_lane_a) then
                                        v_lane_result := fp_lane_b;
                                    elsif fp32_is_nan(fp_lane_b) then
                                        v_lane_result := fp_lane_a;
                                    elsif v_cmp_out = '1' then
                                        v_lane_result := fp_lane_a;
                                    else
                                        v_lane_result := fp_lane_b;
                                    end if;
                                when ISA_FCMP =>
                                    v_lane_result := (others => '0');
                                    for k in 0 to NUM_LANES-1 loop
                                        if k = fp_lane_idx then
                                            fp_cmp_results(k) <= v_cmp_out;
                                        end if;
                                    end loop;
                                when others =>
                                    v_lane_result := (others => '0');
                            end case;

                            -- Store result for this lane
                            for k in 0 to NUM_LANES-1 loop
                                if k = fp_lane_idx then
                                    fp_results(k*32+31 downto k*32) <= v_lane_result;
                                end if;
                            end loop;
                            fp_state <= FP_NEXT_LANE;

                        when FP_SEED =>
                            fp_lane_x <= fp32_ftz(fp_lane_a);
                            if fp_op = ISA_FRCP then
                                fp_lane_y <= frcp_seed(fp_lane_a);
                                fp_is_rsq <= false;
                            else
                                fp_lane_y <= frsq_seed(fp_lane_a);
                                fp_is_rsq <= true;
                            end if;
                            fp_nr_iter <= 1; -- 2 iterations (1, 0)
                            fp_state <= FP_NR_MUL1;

                        -- NR MUL1: x*y (FRCP) or y*y (FRSQ)
                        when FP_NR_MUL1 =>
                            fp_temp <= v_mul_out;
                            if fp_is_rsq then
                                fp_state <= FP_NR_MUL2;
                            else
                                fp_state <= FP_NR_SUB;
                            end if;

                        -- NR MUL2: x*t (FRSQ only)
                        when FP_NR_MUL2 =>
                            fp_temp <= v_mul_out;
                            fp_state <= FP_NR_SUB;

                        -- NR SUB: 2-t (FRCP) or 3-t (FRSQ)
                        when FP_NR_SUB =>
                            fp_temp <= v_add_out;
                            if fp_is_rsq then
                                fp_state <= FP_NR_HALF;
                            else
                                fp_state <= FP_NR_FINAL;
                            end if;

                        -- NR HALF: t*0.5 (FRSQ only)
                        when FP_NR_HALF =>
                            fp_temp <= v_mul_out;
                            fp_state <= FP_NR_FINAL;

                        -- NR FINAL: y*t
                        when FP_NR_FINAL =>
                            fp_lane_y <= v_mul_out;
                            fp_state <= FP_NR_CHECK;

                        -- NR CHECK: more iterations or done
                        when FP_NR_CHECK =>
                            if fp_nr_iter = 0 then
                                if fp_op = ISA_FSQRT then
                                    fp_state <= FP_SQRT_MUL;
                                else
                                    for k in 0 to NUM_LANES-1 loop
                                        if k = fp_lane_idx then
                                            fp_results(k*32+31 downto k*32) <= fp_lane_y;
                                        end if;
                                    end loop;
                                    fp_state <= FP_NEXT_LANE;
                                end if;
                            else
                                fp_nr_iter <= fp_nr_iter - 1;
                                fp_state <= FP_NR_MUL1;
                            end if;

                        -- SQRT final: sqrt(x) = x * rsqrt(x)
                        when FP_SQRT_MUL =>
                            for k in 0 to NUM_LANES-1 loop
                                if k = fp_lane_idx then
                                    fp_results(k*32+31 downto k*32) <= v_mul_out;
                                end if;
                            end loop;
                            fp_state <= FP_NEXT_LANE;

                        when FP_NEXT_LANE =>
                            fp_lane_idx <= fp_lane_idx + 1;
                            fp_state <= FP_FIND_LANE;

                        when FP_DONE =>
                            float_done <= '1';
                            fp_state   <= FP_IDLE;

                    end case;
                end if;
            end if;
        end process p_float;

    end generate g_float;

    ---------------------------------------------------------------------------
    -- No-float: tie off outputs when G_ENABLE_FLOAT = false
    ---------------------------------------------------------------------------
    g_no_float : if not G_ENABLE_FLOAT generate
        float_done   <= '0';
        float_result <= (others => '0');
        float_cmp    <= (others => '0');
    end generate g_no_float;

end architecture rtl;
