-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_gfx_e2e.vhd
-- Standard: VHDL-2008
-- E2E test: gfx_frontend processes BEGIN_RENDERPASS -> DRAW -> END_RENDERPASS
-- command sequences, dispatches VS workgroups, and fires rp_done_pulse.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.gpu_gfx_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gpu_gfx_e2e is
end entity tb_gpu_gfx_e2e;

architecture sim of tb_gpu_gfx_e2e is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal cmd_valid  : std_logic := '0';
    signal cmd_header : cmd_header_t := CMD_HEADER_INIT;
    signal cmd_data   : std_logic_vector(255 downto 0) := (others => '0');
    signal cmd_ready  : std_logic;

    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    signal wg_valid : std_logic;
    signal wg_desc  : workgroup_desc_t;
    signal wg_ready : std_logic := '1'; -- Always accept workgroups

    signal fault_valid  : std_logic;
    signal fault_reason : std_logic_vector(31 downto 0);
    signal busy_sig     : std_logic;
    signal rp_done_pulse : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    ---------------------------------------------------------------------------
    -- Watchdog
    ---------------------------------------------------------------------------
    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    ---------------------------------------------------------------------------
    -- DUT: gfx_frontend
    ---------------------------------------------------------------------------
    dut : entity work.gfx_frontend
        port map (
            clk           => clk,
            rst           => rst,
            cmd_valid     => cmd_valid,
            cmd_header    => cmd_header,
            cmd_data      => cmd_data,
            cmd_ready     => cmd_ready,
            dma_rd_req    => dma_rd_req,
            dma_rd_resp   => dma_rd_resp,
            dma_wr_req    => dma_wr_req,
            dma_wr_data   => dma_wr_data,
            dma_wr_resp   => dma_wr_resp,
            wg_valid      => wg_valid,
            wg_desc       => wg_desc,
            wg_ready      => wg_ready,
            fault_valid   => fault_valid,
            fault_reason  => fault_reason,
            busy          => busy_sig,
            rp_done_pulse => rp_done_pulse
        );

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process

        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        procedure wait_cmd_ready(msg : string) is
        begin
            for i in 1 to 2000 loop
                wait until rising_edge(clk);
                if cmd_ready = '1' then
                    cmd_valid <= '0';
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for cmd_ready)");
        end procedure;

        procedure issue_begin_rp(
            fb_base_v   : std_logic_vector(63 downto 0);
            fb_stride_v : std_logic_vector(31 downto 0);
            width_v     : natural;
            height_v    : natural
        ) is
        begin
            cmd_valid         <= '1';
            cmd_header.opcode <= OPC_BEGIN_RENDERPASS;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"08";
            cmd_header.flags  <= x"00";
            cmd_data          <= (others => '0');
            cmd_data(63 downto 0)    <= fb_base_v;
            cmd_data(95 downto 64)   <= fb_stride_v;
            cmd_data(207 downto 192) <= std_logic_vector(to_unsigned(width_v, 16));
            cmd_data(223 downto 208) <= std_logic_vector(to_unsigned(height_v, 16));
        end procedure;

        procedure issue_draw(
            vertex_count_v : natural;
            first_vertex_v : natural;
            vs_addr_v      : std_logic_vector(63 downto 0);
            fs_addr_v      : std_logic_vector(63 downto 0)
        ) is
        begin
            cmd_valid         <= '1';
            cmd_header.opcode <= OPC_DRAW;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"08";
            cmd_header.flags  <= x"00";
            cmd_data          <= (others => '0');
            cmd_data(31 downto 0)    <= std_logic_vector(to_unsigned(vertex_count_v, 32));
            cmd_data(63 downto 32)   <= std_logic_vector(to_unsigned(first_vertex_v, 32));
            cmd_data(127 downto 64)  <= vs_addr_v;
            cmd_data(191 downto 128) <= fs_addr_v;
        end procedure;

        procedure issue_end_rp is
        begin
            cmd_valid         <= '1';
            cmd_header.opcode <= OPC_END_RENDERPASS;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"01";
            cmd_header.flags  <= x"00";
            cmd_data          <= (others => '0');
        end procedure;

        variable wg_count     : natural;
        variable saw_rp_done  : boolean;
        variable total_wg     : natural;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Full renderpass sequence
        --   BEGIN_RENDERPASS -> DRAW (32 verts = 2 waves) -> END_RENDERPASS
        -----------------------------------------------------------------
        report "Test 1: Full renderpass sequence (32 verts -> 2 VS waves)";

        -- BEGIN_RENDERPASS
        issue_begin_rp(
            fb_base_v   => x"0000000000001000",
            fb_stride_v => x"00000100",
            width_v     => 64,
            height_v    => 64
        );
        wait_cmd_ready("T1: begin_rp cmd_ready");
        wait_cycles(1);
        check(busy_sig = '1', "T1: busy='1' during renderpass");

        -- DRAW with vertex_count=32 -> ceil(32/16) = 2 waves
        issue_draw(
            vertex_count_v => 32,
            first_vertex_v => 0,
            vs_addr_v      => x"0000000000002000",
            fs_addr_v      => x"0000000000003000"
        );

        -- Count workgroup dispatches
        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                check(wg_desc.shader_type = SHADER_TYPE_VS,
                      "T1: wg" & integer'image(wg_count) & " shader_type=VS");
                check(unsigned(wg_desc.wg_id_x) = to_unsigned(wg_count, 16),
                      "T1: wg_id_x=" & integer'image(wg_count));
                wg_count := wg_count + 1;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(wg_count = 2,
              "T1: expected 2 VS waves, got " & integer'image(wg_count));

        wait_cycles(2);

        -- END_RENDERPASS
        issue_end_rp;
        saw_rp_done := false;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if rp_done_pulse = '1' then
                saw_rp_done := true;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(saw_rp_done, "T1: rp_done_pulse fired");
        wait_cycles(1);
        check(busy_sig = '0', "T1: busy='0' after renderpass ends");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Multiple draws in one renderpass
        --   BEGIN_RENDERPASS
        --   DRAW 16 verts -> 1 wave
        --   DRAW 48 verts -> 3 waves
        --   END_RENDERPASS
        --   Verify 4 total workgroups, rp_done_pulse fires
        -----------------------------------------------------------------
        report "Test 2: Multiple draws in one renderpass";

        -- BEGIN_RENDERPASS
        issue_begin_rp(
            fb_base_v   => x"0000000000004000",
            fb_stride_v => x"00000200",
            width_v     => 128,
            height_v    => 128
        );
        wait_cmd_ready("T2: begin_rp cmd_ready");
        wait_cycles(1);

        total_wg := 0;

        -- DRAW #1: 16 verts -> 1 wave
        issue_draw(
            vertex_count_v => 16,
            first_vertex_v => 0,
            vs_addr_v      => x"0000000000005000",
            fs_addr_v      => x"0000000000006000"
        );
        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                check(wg_desc.shader_type = SHADER_TYPE_VS,
                      "T2-D1: shader_type=VS");
                wg_count := wg_count + 1;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(wg_count = 1,
              "T2-D1: expected 1 wave, got " & integer'image(wg_count));
        total_wg := total_wg + wg_count;

        wait_cycles(2);

        -- DRAW #2: 48 verts -> 3 waves
        issue_draw(
            vertex_count_v => 48,
            first_vertex_v => 16,
            vs_addr_v      => x"0000000000005000",
            fs_addr_v      => x"0000000000006000"
        );
        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                check(wg_desc.shader_type = SHADER_TYPE_VS,
                      "T2-D2: shader_type=VS");
                wg_count := wg_count + 1;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(wg_count = 3,
              "T2-D2: expected 3 waves, got " & integer'image(wg_count));
        total_wg := total_wg + wg_count;

        check(total_wg = 4,
              "T2: total workgroups expected 4, got " & integer'image(total_wg));

        wait_cycles(2);

        -- END_RENDERPASS
        issue_end_rp;
        saw_rp_done := false;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if rp_done_pulse = '1' then
                saw_rp_done := true;
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        check(saw_rp_done, "T2: rp_done_pulse fired");

        -----------------------------------------------------------------
        report "=== ALL GPU_GFX_E2E TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
