-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_tex_unit.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_tex_unit: issue coord, verify cache request, respond, verify output.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_gfx_tex_unit is
end entity tb_gfx_tex_unit;

architecture sim of tb_gfx_tex_unit is

    signal clk              : std_logic := '0';
    signal rst              : std_logic := '1';
    signal req_valid        : std_logic := '0';
    signal req_u            : std_logic_vector(31 downto 0) := (others => '0');
    signal req_v            : std_logic_vector(31 downto 0) := (others => '0');
    signal req_img_idx      : std_logic_vector(7 downto 0) := (others => '0');
    signal req_sampler_idx  : std_logic_vector(7 downto 0) := (others => '0');
    signal req_ready        : std_logic;
    signal resp_valid       : std_logic;
    signal resp_data        : std_logic_vector(31 downto 0);
    signal cache_req_valid  : std_logic;
    signal cache_req_tex_id : std_logic_vector(7 downto 0);
    signal cache_req_addr   : std_logic_vector(23 downto 0);
    signal cache_resp_valid : std_logic := '0';
    signal cache_resp_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal cache_resp_hit   : std_logic := '0';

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

    dut : entity work.gfx_tex_unit
        port map (
            clk              => clk,
            rst              => rst,
            req_valid        => req_valid,
            req_u            => req_u,
            req_v            => req_v,
            req_img_idx      => req_img_idx,
            req_sampler_idx  => req_sampler_idx,
            req_ready        => req_ready,
            resp_valid       => resp_valid,
            resp_data        => resp_data,
            cache_req_valid  => cache_req_valid,
            cache_req_tex_id => cache_req_tex_id,
            cache_req_addr   => cache_req_addr,
            cache_resp_valid => cache_resp_valid,
            cache_resp_data  => cache_resp_data,
            cache_resp_hit   => cache_resp_hit
        );

    stim : process
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Submit a texture sample request, verify cache request
        -- U = 0x3F000000 (0.5f), V = 0x3F000000 (0.5f)
        -- For U: mantissa bits [22:15] = 0x00 (since 0.5 = 1.0 * 2^-1,
        --   mantissa is 0, so bits [22:15] = 0x00)
        -- For a more testable value, use a coordinate where the mantissa
        -- has visible bits. Let's use U=0x3F008000 and V=0x3F010000.
        -- U mantissa[22:15] = 0x01, V mantissa[22:15] = 0x02
        -- Expected byte_offset = (0x02 * 256 + 0x01) * 4 = (513) * 4 = 2052
        -- = 0x000804
        -----------------------------------------------------------------
        report "Test 1: Submit sample request, check cache interface";
        req_valid       <= '1';
        req_u           <= x"3F008000"; -- mantissa[22:15] = 0x01
        req_v           <= x"3F010000"; -- mantissa[22:15] = 0x02
        req_img_idx     <= x"05";
        req_sampler_idx <= x"00";
        wait until rising_edge(clk);
        req_valid <= '0';

        -- Wait for cache request
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if cache_req_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T1: cache req timeout");
        end loop;
        check(cache_req_valid = '1', "T1: cache_req_valid asserted");
        check(cache_req_tex_id = x"05", "T1: tex_id passthrough");
        -- Verify address: byte_offset = iv*256*4 + iu*4 = 0x02*0x400 + 0x01*0x04
        -- = 0x804. addr = 0x000804
        check(cache_req_addr = x"000804", "T1: computed addr");

        -----------------------------------------------------------------
        -- Test 2: Respond with cache hit, verify output texel
        -- Cache line is 128 bits = 4 texels.
        -- addr[3:2] = byte_offset[3:2] = 0x804 => bits[3:2] = "01"
        -- So texel index = 1 within the cache line.
        -- Line data: texel0=0xAABBCCDD, texel1=0x11223344,
        --            texel2=0x55667788, texel3=0x99AABBCC
        -----------------------------------------------------------------
        report "Test 2: Cache hit, verify texel extraction";
        cache_resp_valid <= '1';
        cache_resp_hit   <= '1';
        cache_resp_data  <= x"99AABBCC" & x"55667788" & x"11223344" & x"AABBCCDD";
        wait until rising_edge(clk);
        cache_resp_valid <= '0';
        cache_resp_hit   <= '0';

        -- Wait for response
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T2: resp timeout");
        end loop;
        check(resp_valid = '1', "T2: resp_valid");
        -- texel at index 1 = 0x11223344
        check(resp_data = x"11223344", "T2: texel data at index 1");

        -- Check that unit is ready for next request
        wait until rising_edge(clk);
        check(req_ready = '1', "T2: ready after completion");

        -----------------------------------------------------------------
        -- Test 3: Cache miss -> output should be zero
        -----------------------------------------------------------------
        report "Test 3: Cache miss returns zero";
        req_valid       <= '1';
        req_u           <= x"3F000000"; -- U=0.5
        req_v           <= x"3F000000"; -- V=0.5
        req_img_idx     <= x"07";
        req_sampler_idx <= x"00";
        wait until rising_edge(clk);
        req_valid <= '0';

        -- Wait for cache request
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if cache_req_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T3: cache req timeout");
        end loop;

        -- Respond with miss
        cache_resp_valid <= '1';
        cache_resp_hit   <= '0';
        cache_resp_data  <= (others => '0');
        wait until rising_edge(clk);
        cache_resp_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T3: resp timeout");
        end loop;
        check(resp_valid = '1', "T3: resp_valid on miss");
        check(resp_data = x"00000000", "T3: miss returns zero");

        -----------------------------------------------------------------
        -- Test 4: Back-to-back requests
        -----------------------------------------------------------------
        report "Test 4: Back-to-back requests";
        wait until rising_edge(clk);

        -- First request
        req_valid   <= '1';
        req_u       <= x"3F020000"; -- mantissa[22:15] = 0x04
        req_v       <= x"3F030000"; -- mantissa[22:15] = 0x06
        req_img_idx <= x"01";
        wait until rising_edge(clk);
        req_valid <= '0';

        -- Wait for cache request
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if cache_req_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T4a: cache req timeout");
        end loop;
        check(cache_req_tex_id = x"01", "T4a: tex_id");

        -- Respond
        cache_resp_valid <= '1';
        cache_resp_hit   <= '1';
        cache_resp_data  <= x"AAAA0000" & x"BBBB0000" & x"CCCC0000" & x"DDDD0000";
        wait until rising_edge(clk);
        cache_resp_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T4a: resp timeout");
        end loop;
        check(resp_valid = '1', "T4a: resp_valid");

        -- Second request immediately
        req_valid   <= '1';
        req_u       <= x"3F008000";
        req_v       <= x"3F008000";
        req_img_idx <= x"02";
        wait until rising_edge(clk);
        req_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if cache_req_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T4b: cache req timeout");
        end loop;
        check(cache_req_tex_id = x"02", "T4b: tex_id for second req");

        cache_resp_valid <= '1';
        cache_resp_hit   <= '1';
        cache_resp_data  <= x"11110000" & x"22220000" & x"33330000" & x"44440000";
        wait until rising_edge(clk);
        cache_resp_valid <= '0';

        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if resp_valid = '1' then
                exit;
            end if;
            check(cyc < 10, "T4b: resp timeout");
        end loop;
        check(resp_valid = '1', "T4b: resp_valid");

        -----------------------------------------------------------------
        report "=== ALL GFX_TEX_UNIT TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
