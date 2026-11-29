-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tex_cache.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_tex_cache: fill, hit, miss, tag matching.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_gfx_tex_cache is
end entity tb_gfx_tex_cache;

architecture sim of tb_gfx_tex_cache is

    signal clk            : std_logic := '0';
    signal rst            : std_logic := '1';
    signal req_valid      : std_logic := '0';
    signal req_tex_id     : std_logic_vector(7 downto 0) := (others => '0');
    signal req_addr       : std_logic_vector(23 downto 0) := (others => '0');
    signal req_ready      : std_logic;
    signal resp_valid     : std_logic;
    signal resp_data      : std_logic_vector(127 downto 0);
    signal resp_hit       : std_logic;
    signal fill_valid     : std_logic := '0';
    signal fill_tex_id    : std_logic_vector(7 downto 0) := (others => '0');
    signal fill_addr      : std_logic_vector(23 downto 0) := (others => '0');
    signal fill_data      : std_logic_vector(127 downto 0) := (others => '0');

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

    dut : entity work.gfx_tex_cache
        port map (
            clk            => clk,
            rst            => rst,
            req_valid      => req_valid,
            req_tex_id     => req_tex_id,
            req_addr       => req_addr,
            req_ready      => req_ready,
            resp_valid     => resp_valid,
            resp_data      => resp_data,
            resp_hit       => resp_hit,
            fill_valid     => fill_valid,
            fill_tex_id    => fill_tex_id,
            fill_addr      => fill_addr,
            fill_data      => fill_data
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Miss on empty cache
        -----------------------------------------------------------------
        report "Test 1: Miss on empty cache";
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"000100"; -- line index = addr[11:4] = 0x10
        wait until rising_edge(clk);
        req_valid <= '0';

        -- Wait for response
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T1: response timeout");
        end loop;
        check(resp_valid = '1', "T1: resp_valid");
        check(resp_hit = '0', "T1: should be a miss");

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 2: Fill a line, then hit
        -----------------------------------------------------------------
        report "Test 2: Fill then hit";
        -- Fill: tex_id=0x01, addr=0x000100 (line index=0x10)
        fill_valid  <= '1';
        fill_tex_id <= x"01";
        fill_addr   <= x"000100";
        fill_data   <= x"DEADBEEF_CAFEBABE_12345678_AABBCCDD";
        wait until rising_edge(clk);
        fill_valid <= '0';
        wait until rising_edge(clk);

        -- Request same address: should hit
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"000100";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T2: response timeout");
        end loop;
        check(resp_valid = '1', "T2: resp_valid");
        check(resp_hit = '1', "T2: should be a hit");
        check(resp_data = x"DEADBEEF_CAFEBABE_12345678_AABBCCDD",
              "T2: data mismatch");

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 3: Different tex_id, same address -> miss (tag mismatch)
        -----------------------------------------------------------------
        report "Test 3: Different tex_id -> miss";
        req_valid  <= '1';
        req_tex_id <= x"02"; -- different texture
        req_addr   <= x"000100";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T3: response timeout");
        end loop;
        check(resp_valid = '1', "T3: resp_valid");
        check(resp_hit = '0', "T3: different tex_id should miss");

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 4: Same tex_id, different high address bits -> miss
        -- addr=0x001100 has same line index (bits[11:4]=0x10) but
        -- different tag (addr[23:12]=0x001 vs 0x000)
        -----------------------------------------------------------------
        report "Test 4: Same line index, different tag -> miss";
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"001100"; -- tag = 0x01 & 0x001 != 0x01 & 0x000
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T4: response timeout");
        end loop;
        check(resp_valid = '1', "T4: resp_valid");
        check(resp_hit = '0', "T4: different high addr should miss");

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 5: Fill second line, verify both lines work
        -----------------------------------------------------------------
        report "Test 5: Fill second line, verify both";
        fill_valid  <= '1';
        fill_tex_id <= x"01";
        fill_addr   <= x"000200"; -- line index = 0x20
        fill_data   <= x"11111111_22222222_33333333_44444444";
        wait until rising_edge(clk);
        fill_valid <= '0';
        wait until rising_edge(clk);

        -- Hit on second line
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"000200";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T5a: response timeout");
        end loop;
        check(resp_hit = '1', "T5a: second line hit");
        check(resp_data = x"11111111_22222222_33333333_44444444",
              "T5a: second line data");

        wait until rising_edge(clk);

        -- First line should still hit
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"000100";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T5b: response timeout");
        end loop;
        check(resp_hit = '1', "T5b: first line still hit");

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 6: Fill overwrites existing line (conflict)
        -----------------------------------------------------------------
        report "Test 6: Fill overwrite (conflict)";
        -- Fill same line index with different tag
        fill_valid  <= '1';
        fill_tex_id <= x"03";
        fill_addr   <= x"000100"; -- same line index as test 2
        fill_data   <= x"FFFFFFFF_EEEEEEEE_DDDDDDDD_CCCCCCCC";
        wait until rising_edge(clk);
        fill_valid <= '0';
        wait until rising_edge(clk);

        -- Old tex_id=0x01 should now miss
        req_valid  <= '1';
        req_tex_id <= x"01";
        req_addr   <= x"000100";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T6a: response timeout");
        end loop;
        check(resp_hit = '0', "T6a: old tag evicted, should miss");

        wait until rising_edge(clk);

        -- New tex_id=0x03 should hit
        req_valid  <= '1';
        req_tex_id <= x"03";
        req_addr   <= x"000100";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T6b: response timeout");
        end loop;
        check(resp_hit = '1', "T6b: new tag should hit");
        check(resp_data = x"FFFFFFFF_EEEEEEEE_DDDDDDDD_CCCCCCCC",
              "T6b: new data");

        -----------------------------------------------------------------
        report "=== ALL GFX_TEX_CACHE TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
