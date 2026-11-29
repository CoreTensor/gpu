-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_attr_buffer.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_attr_buffer: write/read attributes, write/read interp modes.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_gfx_attr_buffer is
end entity tb_gfx_attr_buffer;

architecture sim of tb_gfx_attr_buffer is

    signal clk           : std_logic := '0';
    signal rst           : std_logic := '1';
    signal wr_valid      : std_logic := '0';
    signal wr_addr       : std_logic_vector(6 downto 0) := (others => '0');
    signal wr_data       : std_logic_vector(31 downto 0) := (others => '0');
    signal rd_addr       : std_logic_vector(6 downto 0) := (others => '0');
    signal rd_data       : std_logic_vector(31 downto 0);
    signal mode_wr_valid : std_logic := '0';
    signal mode_wr_idx   : std_logic_vector(4 downto 0) := (others => '0');
    signal mode_wr_data  : std_logic_vector(1 downto 0) := (others => '0');
    signal mode_rd_idx   : std_logic_vector(4 downto 0) := (others => '0');
    signal mode_rd_data  : std_logic_vector(1 downto 0);

    -- Base pattern for attribute data: 0x00100000 + index
    -- Stays well within natural range
    constant ATTR_BASE : natural := 16#00100000#;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_attr_buffer
        port map (
            clk           => clk,
            rst           => rst,
            wr_valid      => wr_valid,
            wr_addr       => wr_addr,
            wr_data       => wr_data,
            rd_addr       => rd_addr,
            rd_data       => rd_data,
            mode_wr_valid => mode_wr_valid,
            mode_wr_idx   => mode_wr_idx,
            mode_wr_data  => mode_wr_data,
            mode_rd_idx   => mode_rd_idx,
            mode_rd_data  => mode_rd_data
        );

    stim : process
        variable expected : std_logic_vector(31 downto 0);
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Write 3 vertices x 32 varyings (96 entries), read back
        -----------------------------------------------------------------
        report "Test 1: Write all 96 attribute entries";
        for i in 0 to 95 loop
            wr_valid <= '1';
            wr_addr  <= std_logic_vector(to_unsigned(i, 7));
            wr_data  <= std_logic_vector(to_unsigned(ATTR_BASE + i, 32));
            wait until rising_edge(clk);
        end loop;
        wr_valid <= '0';
        wait until rising_edge(clk);

        report "Test 1: Read back and verify all 96 entries";
        for i in 0 to 95 loop
            rd_addr <= std_logic_vector(to_unsigned(i, 7));
            wait until rising_edge(clk); -- present address
            wait until rising_edge(clk); -- read latency
            expected := std_logic_vector(to_unsigned(ATTR_BASE + i, 32));
            check(rd_data = expected,
                  "Attr[" & integer'image(i) & "]");
        end loop;

        -----------------------------------------------------------------
        -- Test 2: Vertex boundary check (vertex 0: 0-31, v1: 32-63, v2: 64-95)
        -----------------------------------------------------------------
        report "Test 2: Check vertex boundary entries";
        -- Read entry 0 (vertex 0, varying 0)
        rd_addr <= std_logic_vector(to_unsigned(0, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = std_logic_vector(to_unsigned(ATTR_BASE + 0, 32)),
              "V0 varying 0");

        -- Read entry 32 (vertex 1, varying 0)
        rd_addr <= std_logic_vector(to_unsigned(32, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = std_logic_vector(to_unsigned(ATTR_BASE + 32, 32)),
              "V1 varying 0");

        -- Read entry 64 (vertex 2, varying 0)
        rd_addr <= std_logic_vector(to_unsigned(64, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = std_logic_vector(to_unsigned(ATTR_BASE + 64, 32)),
              "V2 varying 0");

        -----------------------------------------------------------------
        -- Test 3: Overwrite and re-read single entry
        -----------------------------------------------------------------
        report "Test 3: Overwrite entry 10";
        wr_valid <= '1';
        wr_addr  <= std_logic_vector(to_unsigned(10, 7));
        wr_data  <= x"DEADBEEF";
        wait until rising_edge(clk);
        wr_valid <= '0';

        rd_addr <= std_logic_vector(to_unsigned(10, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = x"DEADBEEF", "Overwritten entry 10");

        -----------------------------------------------------------------
        -- Test 4: Write interpolation modes
        -----------------------------------------------------------------
        report "Test 4: Write interpolation modes";
        -- SMOOTH=00, FLAT=01, NOPERSPECTIVE=10
        for i in 0 to 31 loop
            mode_wr_valid <= '1';
            mode_wr_idx   <= std_logic_vector(to_unsigned(i, 5));
            mode_wr_data  <= std_logic_vector(to_unsigned(i mod 3, 2));
            wait until rising_edge(clk);
        end loop;
        mode_wr_valid <= '0';
        wait until rising_edge(clk);

        report "Test 4: Read back interpolation modes";
        for i in 0 to 31 loop
            mode_rd_idx <= std_logic_vector(to_unsigned(i, 5));
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            check(mode_rd_data = std_logic_vector(to_unsigned(i mod 3, 2)),
                  "Mode[" & integer'image(i) & "]");
        end loop;

        -----------------------------------------------------------------
        -- Test 5: Mode write does not affect attribute memory
        -----------------------------------------------------------------
        report "Test 5: Mode write independence from attribute memory";
        rd_addr <= std_logic_vector(to_unsigned(0, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = std_logic_vector(to_unsigned(ATTR_BASE, 32)),
              "Attr[0] unchanged after mode writes");

        -----------------------------------------------------------------
        -- Test 6: Simultaneous write and read to different addresses
        -----------------------------------------------------------------
        report "Test 6: Simultaneous write/read";
        wr_valid <= '1';
        wr_addr  <= std_logic_vector(to_unsigned(50, 7));
        wr_data  <= x"CAFEBABE";
        rd_addr  <= std_logic_vector(to_unsigned(5, 7));
        wait until rising_edge(clk);
        wr_valid <= '0';
        wait until rising_edge(clk);
        -- Read of addr 5 should still return old value
        check(rd_data = std_logic_vector(to_unsigned(ATTR_BASE + 5, 32)),
              "Concurrent read addr 5 unaffected");

        -- Now verify the write landed
        rd_addr <= std_logic_vector(to_unsigned(50, 7));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        check(rd_data = x"CAFEBABE", "Write addr 50 landed");

        -----------------------------------------------------------------
        report "=== ALL GFX_ATTR_BUFFER TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
