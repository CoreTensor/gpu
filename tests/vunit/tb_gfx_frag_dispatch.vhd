-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gfx_frag_dispatch.vhd
-- Standard: VHDL-2008
-- Testbench for gfx_frag_dispatch: feed 4 quads, verify workgroup_desc output.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_types_pkg.all;
use work.gpu_gfx_pkg.all;

entity tb_gfx_frag_dispatch is
end entity tb_gfx_frag_dispatch;

architecture sim of tb_gfx_frag_dispatch is

    signal clk        : std_logic := '0';
    signal rst        : std_logic := '1';
    signal in_quad    : frag_quad_t := FRAG_QUAD_INIT;
    signal in_valid   : std_logic := '0';
    signal in_ready   : std_logic;
    signal fs_addr    : std_logic_vector(63 downto 0) := (others => '0');
    signal desc_root  : std_logic_vector(31 downto 0) := (others => '0');
    signal param_addr : std_logic_vector(63 downto 0) := (others => '0');
    signal wg_valid   : std_logic;
    signal wg_desc    : workgroup_desc_t;
    signal wg_ready   : std_logic := '0';
    signal done       : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    function make_quad(qx, qy : natural; tid : natural) return frag_quad_t is
        variable q : frag_quad_t;
    begin
        q.valid  := '1';
        q.mask   := "1111";
        q.x      := std_logic_vector(to_unsigned(qx, 16));
        q.y      := std_logic_vector(to_unsigned(qy, 16));
        q.tri_id := std_logic_vector(to_unsigned(tid, 16));
        q.bary_i := (others => '0');
        q.bary_j := (others => '0');
        q.z      := (others => '0');
        return q;
    end function;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "WATCHDOG TIMEOUT" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.gfx_frag_dispatch
        port map (
            clk        => clk,
            rst        => rst,
            in_quad    => in_quad,
            in_valid   => in_valid,
            in_ready   => in_ready,
            fs_addr    => fs_addr,
            desc_root  => desc_root,
            param_addr => param_addr,
            wg_valid   => wg_valid,
            wg_desc    => wg_desc,
            wg_ready   => wg_ready,
            done       => done
        );

    stim : process
        variable saw_done : boolean;
    begin
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -- Set up shader info
        fs_addr    <= x"0000000000001000";
        desc_root  <= x"0000ABCD";
        param_addr <= x"0000000000002000";

        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 1: Feed 4 quads, verify workgroup descriptor
        -----------------------------------------------------------------
        report "Test 1: Feed 4 quads -> 1 wave";

        for qi in 0 to 3 loop
            -- Wait until ready
            for cyc in 0 to 20 loop
                if in_ready = '1' then
                    exit;
                end if;
                wait until rising_edge(clk);
                check(cyc < 20, "T1: in_ready timeout quad " & integer'image(qi));
            end loop;

            in_valid <= '1';
            in_quad  <= make_quad(qi * 2, 0, qi + 1);
            wait until rising_edge(clk);
            in_valid <= '0';
        end loop;

        -- Wait for wg_valid
        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "T1: wg_valid timeout");
        end loop;

        check(wg_valid = '1', "T1: wg_valid asserted");
        check(wg_desc.shader_type = SHADER_TYPE_FS,
              "T1: shader_type should be FS");
        check(wg_desc.kernel_addr = x"0000000000001000",
              "T1: kernel_addr = fs_addr");
        check(wg_desc.desc_root = x"0000ABCD",
              "T1: desc_root");
        check(wg_desc.param_addr = x"0000000000002000",
              "T1: param_addr");
        check(wg_desc.num_waves = x"1",
              "T1: num_waves = 1");

        -- Accept the workgroup
        wg_ready <= '1';
        wait until rising_edge(clk);
        wg_ready <= '0';

        -- Wait for done pulse
        saw_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
        end loop;
        check(saw_done, "T1: done pulse");

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Test 2: Second wave with different shader address
        -----------------------------------------------------------------
        report "Test 2: Second wave with different fs_addr";
        fs_addr   <= x"0000000000003000";
        desc_root <= x"0000DEFA";

        for qi in 0 to 3 loop
            for cyc in 0 to 20 loop
                if in_ready = '1' then
                    exit;
                end if;
                wait until rising_edge(clk);
                check(cyc < 20, "T2: in_ready timeout quad " & integer'image(qi));
            end loop;

            in_valid <= '1';
            in_quad  <= make_quad(qi * 2, 4, qi + 10);
            wait until rising_edge(clk);
            in_valid <= '0';
        end loop;

        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "T2: wg_valid timeout");
        end loop;

        check(wg_valid = '1', "T2: wg_valid");
        check(wg_desc.shader_type = SHADER_TYPE_FS,
              "T2: shader_type FS");
        check(wg_desc.kernel_addr = x"0000000000003000",
              "T2: new fs_addr");
        check(wg_desc.desc_root = x"0000DEFA",
              "T2: new desc_root");

        wg_ready <= '1';
        wait until rising_edge(clk);
        wg_ready <= '0';

        saw_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
        end loop;
        check(saw_done, "T2: done pulse");

        -----------------------------------------------------------------
        -- Test 3: Verify wg_ready backpressure
        -----------------------------------------------------------------
        report "Test 3: Backpressure (wg_ready held low)";
        wait until rising_edge(clk);

        for qi in 0 to 3 loop
            for cyc in 0 to 20 loop
                if in_ready = '1' then
                    exit;
                end if;
                wait until rising_edge(clk);
                check(cyc < 20, "T3: in_ready timeout");
            end loop;

            in_valid <= '1';
            in_quad  <= make_quad(qi * 2, 8, qi + 20);
            wait until rising_edge(clk);
            in_valid <= '0';
        end loop;

        -- Wait for wg_valid but do NOT assert wg_ready
        for cyc in 0 to 20 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                exit;
            end if;
            check(cyc < 20, "T3: wg_valid timeout");
        end loop;
        check(wg_valid = '1', "T3: wg_valid while backpressured");

        -- Hold for a few cycles, check wg_valid stays asserted
        for cyc in 0 to 3 loop
            wait until rising_edge(clk);
            check(wg_valid = '1', "T3: wg_valid held during backpressure");
        end loop;

        -- Now accept
        wg_ready <= '1';
        wait until rising_edge(clk);
        wg_ready <= '0';

        saw_done := false;
        for cyc in 0 to 10 loop
            wait until rising_edge(clk);
            if done = '1' then
                saw_done := true;
                exit;
            end if;
        end loop;
        check(saw_done, "T3: done pulse after backpressure release");

        -----------------------------------------------------------------
        report "=== ALL GFX_FRAG_DISPATCH TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
