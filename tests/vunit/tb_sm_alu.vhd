-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_alu.vhd
-- Standard: VHDL-2008
-- Testbench for 16-lane SIMD combinational ALU

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;

entity tb_sm_alu is
end entity tb_sm_alu;

architecture sim of tb_sm_alu is

    signal clk        : std_logic := '0';

    signal alu_op     : std_logic_vector(7 downto 0)   := (others => '0');
    signal subop      : std_logic_vector(5 downto 0)   := (others => '0');
    signal is_imm     : std_logic                      := '0';
    signal imm12      : std_logic_vector(11 downto 0)  := (others => '0');
    signal a_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal b_data     : std_logic_vector(511 downto 0) := (others => '0');
    signal exec_mask  : std_logic_vector(15 downto 0)  := (others => '0');
    signal result     : std_logic_vector(511 downto 0);
    signal cmp_result : std_logic_vector(15 downto 0);

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Broadcast a 32-bit value to all 16 lanes
    function broadcast(val : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(511 downto 0);
    begin
        for i in 0 to 15 loop
            r(i*32+31 downto i*32) := val;
        end loop;
        return r;
    end function;

    -- Set each lane to a different value: lane i = base + i
    function lane_ramp(base : integer)
        return std_logic_vector is
        variable r : std_logic_vector(511 downto 0);
    begin
        for i in 0 to 15 loop
            r(i*32+31 downto i*32) := std_logic_vector(to_unsigned(base + i, 32));
        end loop;
        return r;
    end function;

    -- Extract lane from 512-bit packed data
    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

begin

    clk <= not clk after 5 ns;

    -- Watchdog: 50us timeout
    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_alu
        port map (
            clk        => clk,
            rst        => '0',
            alu_op     => alu_op,
            subop      => subop,
            is_imm     => is_imm,
            imm12      => imm12,
            a_data     => a_data,
            b_data     => b_data,
            exec_mask  => exec_mask,
            result     => result,
            cmp_result => cmp_result,
            float_start => '0',
            float_done  => open,
            float_result=> open,
            float_cmp   => open
        );

    stim : process
    begin

        -----------------------------------------------------------------
        -- Test 1: ADD across 16 lanes
        -----------------------------------------------------------------
        report "Test 1: ADD across 16 lanes";
        alu_op    <= ISA_ADD;
        subop     <= (others => '0');
        is_imm    <= '0';
        imm12     <= (others => '0');
        a_data    <= lane_ramp(100);
        b_data    <= lane_ramp(200);
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(300 + 2*i, 32)),
                  "ADD lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 2: SUB
        -----------------------------------------------------------------
        report "Test 2: SUB";
        alu_op    <= ISA_SUB;
        a_data    <= broadcast(std_logic_vector(to_unsigned(1000, 32)));
        b_data    <= lane_ramp(0);
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(1000 - i, 32)),
                  "SUB lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 3: AND/OR/XOR
        -----------------------------------------------------------------
        report "Test 3: AND";
        alu_op    <= ISA_AND;
        a_data    <= broadcast(x"FF00FF00");
        b_data    <= broadcast(x"0F0F0F0F");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"0F000F00",
                  "AND lane " & integer'image(i));
        end loop;

        report "Test 3: OR";
        alu_op <= ISA_OR;
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"FF0FFF0F",
                  "OR lane " & integer'image(i));
        end loop;

        report "Test 3: XOR";
        alu_op <= ISA_XOR;
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"F00FF00F",
                  "XOR lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 4: SHL
        -----------------------------------------------------------------
        report "Test 4: SHL";
        alu_op    <= ISA_SHL;
        a_data    <= broadcast(x"00000001");
        b_data    <= broadcast(x"00000004");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00000010",
                  "SHL lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 5: SHR (logical)
        -----------------------------------------------------------------
        report "Test 5: SHR";
        alu_op    <= ISA_SHR;
        a_data    <= broadcast(x"80000000");
        b_data    <= broadcast(x"00000004");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"08000000",
                  "SHR lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 6: SAR (arithmetic shift right)
        -----------------------------------------------------------------
        report "Test 6: SAR";
        alu_op    <= ISA_SAR;
        a_data    <= broadcast(x"80000000");
        b_data    <= broadcast(x"00000004");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"F8000000",
                  "SAR lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 7: MIN/MAX (signed)
        -----------------------------------------------------------------
        report "Test 7: MIN (signed)";
        alu_op    <= ISA_MIN;
        a_data    <= broadcast(x"FFFFFFFE");  -- -2 signed
        b_data    <= broadcast(x"00000003");  -- 3 signed
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"FFFFFFFE",
                  "MIN lane " & integer'image(i));
        end loop;

        report "Test 7: MAX (signed)";
        alu_op <= ISA_MAX;
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00000003",
                  "MAX lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 8: MINU/MAXU (unsigned)
        -----------------------------------------------------------------
        report "Test 8: MINU (unsigned)";
        alu_op    <= ISA_MINU;
        a_data    <= broadcast(x"FFFFFFFE");
        b_data    <= broadcast(x"00000003");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00000003",
                  "MINU lane " & integer'image(i));
        end loop;

        report "Test 8: MAXU (unsigned)";
        alu_op <= ISA_MAXU;
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"FFFFFFFE",
                  "MAXU lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 9: MUL_LO
        -----------------------------------------------------------------
        report "Test 9: MUL_LO";
        alu_op    <= ISA_MUL_LO;
        a_data    <= broadcast(x"00000064");  -- 100
        b_data    <= broadcast(x"000000C8");  -- 200
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00004E20",
                  "MUL_LO lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 10: CMP.EQ and CMP.NE
        -----------------------------------------------------------------
        report "Test 10: CMP.EQ";
        alu_op    <= ISA_CMP;
        subop     <= CMP_EQ;
        a_data    <= lane_ramp(0);
        b_data    <= broadcast(x"00000005");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            if i = 5 then
                check(cmp_result(i) = '1', "CMP.EQ lane 5 should be 1");
            else
                check(cmp_result(i) = '0', "CMP.EQ lane " & integer'image(i) & " should be 0");
            end if;
        end loop;

        report "Test 10: CMP.NE";
        subop <= CMP_NE;
        wait for 1 ns;
        for i in 0 to 15 loop
            if i = 5 then
                check(cmp_result(i) = '0', "CMP.NE lane 5 should be 0");
            else
                check(cmp_result(i) = '1', "CMP.NE lane " & integer'image(i) & " should be 1");
            end if;
        end loop;

        -----------------------------------------------------------------
        -- Test 11: CMP.LT and CMP.GE (signed)
        -----------------------------------------------------------------
        report "Test 11: CMP.LT (signed)";
        alu_op    <= ISA_CMP;
        subop     <= CMP_LT;
        a_data    <= broadcast(x"FFFFFFFD");  -- -3 signed
        b_data    <= broadcast(x"00000000");
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(cmp_result(i) = '1', "CMP.LT lane " & integer'image(i) & " should be 1");
        end loop;

        report "Test 11: CMP.GE (signed)";
        subop <= CMP_GE;
        wait for 1 ns;
        for i in 0 to 15 loop
            check(cmp_result(i) = '0', "CMP.GE lane " & integer'image(i) & " should be 0");
        end loop;

        -----------------------------------------------------------------
        -- Test 12: EXEC_MASK masking
        -----------------------------------------------------------------
        report "Test 12: EXEC_MASK masking";
        alu_op    <= ISA_ADD;
        subop     <= (others => '0');
        a_data    <= lane_ramp(100);
        b_data    <= lane_ramp(200);
        exec_mask <= x"00FF";  -- only lanes 0-7 active
        wait for 1 ns;
        for i in 0 to 7 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(300 + 2*i, 32)),
                  "MASK ADD lane " & integer'image(i));
        end loop;
        for i in 8 to 15 loop
            check(get_lane(result, i) = x"00000000",
                  "MASK zero lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 13: ADDI (immediate)
        -----------------------------------------------------------------
        report "Test 13: ADDI (immediate)";
        alu_op    <= ISA_ADDI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000000101010";  -- 42
        a_data    <= lane_ramp(0);
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(i + 42, 32)),
                  "ADDI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 14: MOV (passthrough a_val)
        -----------------------------------------------------------------
        report "Test 14: MOV";
        alu_op    <= ISA_MOV;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= (others => '0');
        a_data    <= lane_ramp(42);
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(42 + i, 32)),
                  "MOV lane " & integer'image(i));
        end loop;

        -- Verify masked lanes produce zero
        exec_mask <= x"000F";
        wait for 1 ns;
        for i in 0 to 3 loop
            check(get_lane(result, i) = std_logic_vector(to_unsigned(42 + i, 32)),
                  "MOV mask active lane " & integer'image(i));
        end loop;
        for i in 4 to 15 loop
            check(get_lane(result, i) = x"00000000",
                  "MOV mask inactive lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 15: ANDI (immediate)
        -----------------------------------------------------------------
        report "Test 15: ANDI (immediate)";
        alu_op    <= ISA_ANDI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000011111111";  -- 0x0FF -> sign-ext 0x000000FF
        a_data    <= broadcast(x"ABCDEF12");
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00000012",
                  "ANDI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 16: ORI (immediate)
        -----------------------------------------------------------------
        report "Test 16: ORI (immediate)";
        alu_op    <= ISA_ORI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000011111111";  -- 0x0FF -> sign-ext 0x000000FF
        a_data    <= broadcast(x"00FF0000");
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00FF00FF",
                  "ORI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 17: XORI (immediate)
        -----------------------------------------------------------------
        report "Test 17: XORI (immediate)";
        alu_op    <= ISA_XORI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000011111111";  -- 0x0FF -> sign-ext 0x000000FF
        a_data    <= broadcast(x"AAAAAAAA");
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"AAAAAA55",
                  "XORI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 18: SHLI (immediate)
        -----------------------------------------------------------------
        report "Test 18: SHLI (immediate)";
        alu_op    <= ISA_SHLI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000000000100";  -- 4 -> sign-ext 0x00000004
        a_data    <= broadcast(x"00000001");
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"00000010",
                  "SHLI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test 19: SHRI (immediate)
        -----------------------------------------------------------------
        report "Test 19: SHRI (immediate)";
        alu_op    <= ISA_SHRI;
        subop     <= (others => '0');
        is_imm    <= '1';
        imm12     <= "000000000100";  -- 4 -> sign-ext 0x00000004
        a_data    <= broadcast(x"80000000");
        b_data    <= (others => '0');
        exec_mask <= x"FFFF";
        wait for 1 ns;
        for i in 0 to 15 loop
            check(get_lane(result, i) = x"08000000",
                  "SHRI lane " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        report "=== ALL SM_ALU TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
