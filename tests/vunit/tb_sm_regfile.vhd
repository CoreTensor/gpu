-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_regfile.vhd
-- Standard: VHDL-2008
-- Testbench for sm_regfile: write-read, partial mask, two-port read,
-- wave isolation, all-64-registers sweep.
-- Note: sm_regfile uses synchronous reads (BRAM inference).
-- Read latency = 1 cycle: set address → wait 1 edge → data valid.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_regfile is
end entity tb_sm_regfile;

architecture sim of tb_sm_regfile is

    constant NUM_LANES : positive := 16;
    constant NUM_REGS  : positive := 64;
    constant NUM_WAVES : positive := 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Read port A
    signal rd_wave_a : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_idx_a  : std_logic_vector(5 downto 0) := (others => '0');
    signal rd_data_a : std_logic_vector(NUM_LANES*32-1 downto 0);

    -- Read port B
    signal rd_wave_b : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_idx_b  : std_logic_vector(5 downto 0) := (others => '0');
    signal rd_data_b : std_logic_vector(NUM_LANES*32-1 downto 0);

    -- Write port
    signal wr_valid : std_logic := '0';
    signal wr_wave  : std_logic_vector(3 downto 0) := (others => '0');
    signal wr_idx   : std_logic_vector(5 downto 0) := (others => '0');
    signal wr_data  : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal wr_mask  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Helper functions
    ---------------------------------------------------------------------------

    -- Pack lane data: set lane i to value v, all others to 0
    function make_lane_data(lane : natural; val : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    begin
        result(lane*32+31 downto lane*32) := val;
        return result;
    end function;

    -- Set all lanes to same value
    function broadcast(val : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(NUM_LANES*32-1 downto 0);
    begin
        for i in 0 to NUM_LANES-1 loop
            result(i*32+31 downto i*32) := val;
        end loop;
        return result;
    end function;

    -- Extract a single lane from packed data
    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.sm_regfile
        generic map (
            NUM_LANES => NUM_LANES,
            NUM_REGS  => NUM_REGS,
            NUM_WAVES => NUM_WAVES
        )
        port map (
            clk       => clk,
            rst       => rst,
            rd_wave_a => rd_wave_a,
            rd_idx_a  => rd_idx_a,
            rd_data_a => rd_data_a,
            rd_wave_b => rd_wave_b,
            rd_idx_b  => rd_idx_b,
            rd_data_b => rd_data_b,
            wr_valid  => wr_valid,
            wr_wave   => wr_wave,
            wr_idx    => wr_idx,
            wr_data   => wr_data,
            wr_mask   => wr_mask
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Build write data where lane i gets base + i
        impure function make_sequential(base : std_logic_vector(31 downto 0))
            return std_logic_vector is
            variable result : std_logic_vector(NUM_LANES*32-1 downto 0);
        begin
            for i in 0 to NUM_LANES-1 loop
                result(i*32+31 downto i*32) :=
                    std_logic_vector(unsigned(base) + to_unsigned(i, 32));
            end loop;
            return result;
        end function;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Write all 16 lanes for r0, read back
        -----------------------------------------------------------------
        report "Test 1: Write all 16 lanes for r0, read back";

        -- Wave=0, write r0 with all lanes: lane i gets 0x1000+i
        wr_valid <= '1';
        wr_wave  <= x"0";
        wr_idx   <= "000000";
        wr_data  <= make_sequential(x"00001000");
        wr_mask  <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';

        -- Wait 1 cycle for write to complete (clocked)
        wait_cycles(1);

        -- Read back via port A (sync read: 1-cycle latency)
        rd_wave_a <= x"0";
        rd_idx_a  <= "000000";
        wait_cycles(2);

        -- Check each lane
        for i in 0 to NUM_LANES-1 loop
            check(get_lane(rd_data_a, i) =
                  std_logic_vector(to_unsigned(16#1000# + i, 32)),
                  "T1: lane " & integer'image(i) & " = 0x" &
                  integer'image(16#1000# + i));
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Write with partial exec_mask
        -----------------------------------------------------------------
        report "Test 2: Write with partial exec_mask (lanes 0-7 only)";

        -- Wave=0, write r1 with all lanes = 0xDEAD0000 + i
        -- wr_mask = 0x00FF (only lanes 0-7)
        wr_valid <= '1';
        wr_wave  <= x"0";
        wr_idx   <= "000001";
        wr_data  <= make_sequential(x"DEAD0000");
        wr_mask  <= x"00FF";
        wait until rising_edge(clk);
        wr_valid <= '0';

        -- Wait for write
        wait_cycles(1);

        -- Read back r1 (sync read: 1-cycle latency)
        rd_wave_a <= x"0";
        rd_idx_a  <= "000001";
        wait_cycles(2);

        -- Lanes 0-7 should have written values
        for i in 0 to 7 loop
            check(get_lane(rd_data_a, i) =
                  std_logic_vector(unsigned'(x"DEAD0000") + to_unsigned(i, 32)),
                  "T2: lane " & integer'image(i) & " has written value");
        end loop;

        -- Lanes 8-15 should be 0 (initial value, never written)
        for i in 8 to 15 loop
            check(get_lane(rd_data_a, i) = x"00000000",
                  "T2: lane " & integer'image(i) & " = 0 (masked off)");
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Two-port read while writing
        -----------------------------------------------------------------
        report "Test 3: Two-port simultaneous read";

        -- Wave=1, write r5 = lane i gets 0xA000+i
        wr_valid <= '1';
        wr_wave  <= x"1";
        wr_idx   <= "000101";
        wr_data  <= make_sequential(x"0000A000");
        wr_mask  <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- Wave=1, write r6 = lane i gets 0xB000+i
        wr_valid <= '1';
        wr_wave  <= x"1";
        wr_idx   <= "000110";
        wr_data  <= make_sequential(x"0000B000");
        wr_mask  <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- Read r5 on port A, r6 on port B simultaneously (sync)
        rd_wave_a <= x"1";
        rd_idx_a  <= "000101";
        rd_wave_b <= x"1";
        rd_idx_b  <= "000110";
        wait_cycles(2);

        -- Verify port A (r5)
        for i in 0 to NUM_LANES-1 loop
            check(get_lane(rd_data_a, i) =
                  std_logic_vector(to_unsigned(16#A000# + i, 32)),
                  "T3: port A lane " & integer'image(i));
        end loop;

        -- Verify port B (r6)
        for i in 0 to NUM_LANES-1 loop
            check(get_lane(rd_data_b, i) =
                  std_logic_vector(to_unsigned(16#B000# + i, 32)),
                  "T3: port B lane " & integer'image(i));
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Wave isolation
        -----------------------------------------------------------------
        report "Test 4: Wave isolation";

        -- Wave=0, write r10 = broadcast(0x11111111)
        wr_valid <= '1';
        wr_wave  <= x"0";
        wr_idx   <= "001010";
        wr_data  <= broadcast(x"11111111");
        wr_mask  <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- Wave=1, write r10 = broadcast(0x22222222)
        wr_valid <= '1';
        wr_wave  <= x"1";
        wr_idx   <= "001010";
        wr_data  <= broadcast(x"22222222");
        wr_mask  <= x"FFFF";
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait_cycles(1);

        -- Read wave=0 r10 via port A, wave=1 r10 via port B (sync)
        rd_wave_a <= x"0";
        rd_idx_a  <= "001010";
        rd_wave_b <= x"1";
        rd_idx_b  <= "001010";
        wait_cycles(2);

        -- Verify wave 0
        for i in 0 to NUM_LANES-1 loop
            check(get_lane(rd_data_a, i) = x"11111111",
                  "T4: wave 0 r10 lane " & integer'image(i) & " = 0x11111111");
        end loop;

        -- Verify wave 1
        for i in 0 to NUM_LANES-1 loop
            check(get_lane(rd_data_b, i) = x"22222222",
                  "T4: wave 1 r10 lane " & integer'image(i) & " = 0x22222222");
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: All 64 registers
        -----------------------------------------------------------------
        report "Test 5: All 64 registers (wave 2)";

        -- Wave=2, for reg_idx 0..63: write all lanes = reg_idx
        for r in 0 to 63 loop
            wr_valid <= '1';
            wr_wave  <= x"2";
            wr_idx   <= std_logic_vector(to_unsigned(r, 6));
            wr_data  <= broadcast(std_logic_vector(to_unsigned(r, 32)));
            wr_mask  <= x"FFFF";
            wait until rising_edge(clk);
            wr_valid <= '0';
        end loop;

        wait_cycles(1);

        -- Read back each register and verify (sync: 1-cycle latency)
        for r in 0 to 63 loop
            rd_wave_a <= x"2";
            rd_idx_a  <= std_logic_vector(to_unsigned(r, 6));
            wait_cycles(2);

            for i in 0 to NUM_LANES-1 loop
                check(get_lane(rd_data_a, i) =
                      std_logic_vector(to_unsigned(r, 32)),
                      "T5: wave 2 r" & integer'image(r) &
                      " lane " & integer'image(i));
            end loop;
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL SM_REGFILE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
