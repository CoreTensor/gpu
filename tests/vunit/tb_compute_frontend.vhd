-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_compute_frontend.vhd
-- Standard: VHDL-2008
-- Testbench for GPU compute frontend: dispatch, kernel validation, workgroup generation

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_compute_frontend is
end entity tb_compute_frontend;

architecture sim of tb_compute_frontend is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal cmd_valid  : std_logic := '0';
    signal cmd_header : cmd_header_t := CMD_HEADER_INIT;
    signal cmd_data   : std_logic_vector(255 downto 0) := (others => '0');
    signal cmd_ready  : std_logic;

    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;

    signal wg_valid : std_logic;
    signal wg_desc  : workgroup_desc_t;
    signal wg_ready : std_logic := '0';

    signal fault_valid  : std_logic;
    signal fault_reason : std_logic_vector(31 downto 0);
    signal busy         : std_logic;

    ---------------------------------------------------------------------------
    -- Memory model: 32KB byte-addressable, indexed by addr(14 downto 0)
    ---------------------------------------------------------------------------
    type mem_t is array (0 to 32767) of std_logic_vector(7 downto 0);

    -- Store a 32-bit little-endian value at byte offset
    procedure store32(variable m : inout mem_t; base : natural; val : std_logic_vector(31 downto 0)) is
    begin
        m(base + 0) := val( 7 downto  0);
        m(base + 1) := val(15 downto  8);
        m(base + 2) := val(23 downto 16);
        m(base + 3) := val(31 downto 24);
    end procedure;

    -- Store a 16-bit little-endian value at byte offset
    procedure store16(variable m : inOut mem_t; base : natural; val : std_logic_vector(15 downto 0)) is
    begin
        m(base + 0) := val( 7 downto 0);
        m(base + 1) := val(15 downto 8);
    end procedure;

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -----------------------------------------------------------------------
        -- Valid kernel header at 0x1000 (32 bytes, little-endian)
        -----------------------------------------------------------------------
        store32(m, 16#1000#, x"4B4F424A");  -- magic = KOBJ
        store16(m, 16#1004#, x"0001");      -- isa_ver = 1
        store16(m, 16#1006#, x"0000");      -- flags = 0
        store32(m, 16#1008#, x"00000400");  -- code_size = 1024
        store32(m, 16#100C#, x"00000000");  -- const_size = 0
        store32(m, 16#1010#, x"00000020");  -- max_regs = 32
        store32(m, 16#1014#, x"00001000");  -- shared_bytes = 4096
        store32(m, 16#1018#, x"00000000");  -- entry_pc = 0
        store32(m, 16#101C#, x"00000000");  -- reserved

        -----------------------------------------------------------------------
        -- Bad kernel header at 0x2000 (wrong magic)
        -----------------------------------------------------------------------
        store32(m, 16#2000#, x"DEADBEEF");  -- magic = bad
        store16(m, 16#2004#, x"0001");
        store16(m, 16#2006#, x"0000");
        store32(m, 16#2008#, x"00000400");
        store32(m, 16#200C#, x"00000000");
        store32(m, 16#2010#, x"00000020");
        store32(m, 16#2014#, x"00001000");
        store32(m, 16#2018#, x"00000000");
        store32(m, 16#201C#, x"00000000");

        -----------------------------------------------------------------------
        -- Kernel with max_regs=128 (too large) at 0x3000
        -----------------------------------------------------------------------
        store32(m, 16#3000#, x"4B4F424A");  -- magic = KOBJ
        store16(m, 16#3004#, x"0001");      -- isa_ver = 1
        store16(m, 16#3006#, x"0000");
        store32(m, 16#3008#, x"00000400");  -- code_size = 1024
        store32(m, 16#300C#, x"00000000");
        store32(m, 16#3010#, x"00000080");  -- max_regs = 128 (> 64)
        store32(m, 16#3014#, x"00000000");
        store32(m, 16#3018#, x"00000000");
        store32(m, 16#301C#, x"00000000");

        -----------------------------------------------------------------------
        -- Kernel with shared_bytes=32768 (too large) at 0x4000
        -----------------------------------------------------------------------
        store32(m, 16#4000#, x"4B4F424A");  -- magic = KOBJ
        store16(m, 16#4004#, x"0001");      -- isa_ver = 1
        store16(m, 16#4006#, x"0000");
        store32(m, 16#4008#, x"00000400");  -- code_size = 1024
        store32(m, 16#400C#, x"00000000");
        store32(m, 16#4010#, x"00000010");  -- max_regs = 16
        store32(m, 16#4014#, x"00008000");  -- shared_bytes = 32768 (> 16384)
        store32(m, 16#4018#, x"00000000");
        store32(m, 16#401C#, x"00000000");

        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- DMA error injection
    signal inject_rd_error : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    ---------------------------------------------------------------------------
    -- Watchdog: 50us timeout
    ---------------------------------------------------------------------------
    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    ---------------------------------------------------------------------------
    -- DUT
    ---------------------------------------------------------------------------
    dut : entity work.compute_frontend
        port map (
            clk          => clk,
            rst          => rst,
            cmd_valid    => cmd_valid,
            cmd_header   => cmd_header,
            cmd_data     => cmd_data,
            cmd_ready    => cmd_ready,
            dma_rd_req   => dma_rd_req,
            dma_rd_resp  => dma_rd_resp,
            wg_valid     => wg_valid,
            wg_desc      => wg_desc,
            wg_ready     => wg_ready,
            fault_valid  => fault_valid,
            fault_reason => fault_reason,
            busy         => busy
        );

    ---------------------------------------------------------------------------
    -- DMA read responder (single process to avoid dual-driver bug)
    ---------------------------------------------------------------------------
    dma_resp_p : process(clk)
        variable addr_base : natural;
        variable beat      : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            dma_rd_resp.ready      <= '0';
            dma_rd_resp.data_valid <= '0';
            dma_rd_resp.data_last  <= '0';

            if dma_rd_req.valid = '1' then
                -- Accept request
                dma_rd_resp.ready <= '1';

                -- Read 16 bytes from memory at aligned address
                addr_base := to_integer(unsigned(dma_rd_req.addr(14 downto 0)));
                -- Truncate to 16-byte alignment
                addr_base := (addr_base / 16) * 16;

                for i in 0 to 15 loop
                    beat(i*8+7 downto i*8) := mem(addr_base + i);
                end loop;

                dma_rd_resp.data       <= beat;
                dma_rd_resp.data_valid <= '1';
                dma_rd_resp.data_last  <= '1';
                dma_rd_resp.rresp_error <= inject_rd_error;
            end if;
        end if;
    end process;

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

        procedure wait_cmd_done(msg : string) is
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

        -- Issue a DISPATCH command
        procedure issue_dispatch(
            kernel_addr_v : std_logic_vector(63 downto 0);
            param_addr_v  : std_logic_vector(63 downto 0);
            desc_root_v   : std_logic_vector(31 downto 0);
            grid_x_v      : natural;
            grid_y_v      : natural;
            grid_z_v      : natural;
            group_x_v     : natural;
            group_y_v     : natural;
            group_z_v     : natural
        ) is
        begin
            cmd_valid         <= '1';
            cmd_header.opcode <= OPC_DISPATCH;
            cmd_header.engine <= ENGINE_GFXC;
            cmd_header.len_dw <= x"09";  -- 8 DW payload + 1 DW header = 9
            cmd_header.flags  <= x"00";
            cmd_data          <= (others => '0');
            cmd_data(63 downto 0)    <= kernel_addr_v;
            cmd_data(127 downto 64)  <= param_addr_v;
            cmd_data(159 downto 128) <= desc_root_v;
            cmd_data(175 downto 160) <= std_logic_vector(to_unsigned(grid_x_v, 16));
            cmd_data(191 downto 176) <= std_logic_vector(to_unsigned(grid_y_v, 16));
            cmd_data(207 downto 192) <= std_logic_vector(to_unsigned(grid_z_v, 16));
            cmd_data(223 downto 208) <= std_logic_vector(to_unsigned(group_x_v, 16));
            cmd_data(239 downto 224) <= std_logic_vector(to_unsigned(group_y_v, 16));
            cmd_data(255 downto 240) <= std_logic_vector(to_unsigned(group_z_v, 16));
        end procedure;

        variable wg_count : natural;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Valid DISPATCH -- 1D grid (1 workgroup)
        -----------------------------------------------------------------
        report "Test 1: Valid DISPATCH -- 1D grid (1 workgroup)";
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 16,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );

        -- Wait for workgroup output
        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                -- Verify workgroup descriptor fields
                check(wg_desc.wg_id_x = x"0000",
                      "T1: wg_id_x = 0, got " & integer'image(to_integer(unsigned(wg_desc.wg_id_x))));
                check(wg_desc.wg_id_y = x"0000",
                      "T1: wg_id_y = 0");
                check(wg_desc.wg_id_z = x"0000",
                      "T1: wg_id_z = 0");
                check(wg_desc.kernel_addr = x"0000000000001000",
                      "T1: kernel_addr");
                check(wg_desc.param_addr = x"0000000000005000",
                      "T1: param_addr");
                check(wg_desc.desc_root = x"00000100",
                      "T1: desc_root");
                check(wg_desc.group_x = std_logic_vector(to_unsigned(16, 16)),
                      "T1: group_x = 16");
                check(wg_desc.group_y = std_logic_vector(to_unsigned(1, 16)),
                      "T1: group_y = 1");
                check(wg_desc.group_z = std_logic_vector(to_unsigned(1, 16)),
                      "T1: group_z = 1");
                check(wg_desc.max_regs = std_logic_vector(to_unsigned(32, 6)),
                      "T1: max_regs = 32");
                check(wg_desc.shared_bytes = std_logic_vector(to_unsigned(4096, 16)),
                      "T1: shared_bytes = 4096");
                check(wg_desc.entry_pc = x"00000000",
                      "T1: entry_pc = 0");
                -- num_waves = ceil(16*1*1 / 16) = 1
                check(wg_desc.num_waves = std_logic_vector(to_unsigned(1, 4)),
                      "T1: num_waves = 1");

                -- Accept the workgroup
                wg_ready <= '1';
                wait until rising_edge(clk);
                wg_ready <= '0';
                wg_count := wg_count + 1;
                exit;
            end if;
        end loop;
        check(wg_count = 1, "T1: expected 1 workgroup, got " & integer'image(wg_count));

        -- Wait for cmd_ready
        wait_cmd_done("T1: cmd done");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Valid DISPATCH -- 1D grid (4 workgroups)
        -----------------------------------------------------------------
        report "Test 2: Valid DISPATCH -- 1D grid (4 workgroups)";
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 256,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 64,
            group_y_v     => 1,
            group_z_v     => 1
        );

        wg_count := 0;
        for i in 1 to 5000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                -- Verify wg_id_x increments: 0, 1, 2, 3
                check(unsigned(wg_desc.wg_id_x) = to_unsigned(wg_count, 16),
                      "T2: wg_id_x = " & integer'image(wg_count) &
                      ", got " & integer'image(to_integer(unsigned(wg_desc.wg_id_x))));
                check(wg_desc.wg_id_y = x"0000", "T2: wg_id_y = 0");
                check(wg_desc.wg_id_z = x"0000", "T2: wg_id_z = 0");
                -- num_waves = ceil(64*1*1 / 16) = 4
                check(wg_desc.num_waves = std_logic_vector(to_unsigned(4, 4)),
                      "T2: num_waves = 4");

                -- Accept the workgroup
                wg_ready <= '1';
                wait until rising_edge(clk);
                wg_ready <= '0';
                wg_count := wg_count + 1;

                if wg_count = 4 then
                    exit;
                end if;
            end if;
        end loop;
        check(wg_count = 4, "T2: expected 4 workgroups, got " & integer'image(wg_count));

        wait_cmd_done("T2: cmd done");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Valid DISPATCH -- 2D grid (4 workgroups)
        -- grid_x=4, grid_y=4, grid_z=1
        -- group_x=2, group_y=2, group_z=1
        -- Workgroups: (0,0,0), (1,0,0), (0,1,0), (1,1,0) -- x innermost
        -----------------------------------------------------------------
        report "Test 3: Valid DISPATCH -- 2D grid (4 workgroups)";
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 4,
            grid_y_v      => 4,
            grid_z_v      => 1,
            group_x_v     => 2,
            group_y_v     => 2,
            group_z_v     => 1
        );

        -- Expected order: (0,0,0), (1,0,0), (0,1,0), (1,1,0)
        wg_count := 0;
        for i in 1 to 5000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                case wg_count is
                    when 0 =>
                        check(unsigned(wg_desc.wg_id_x) = 0 and unsigned(wg_desc.wg_id_y) = 0,
                              "T3: wg0 = (0,0,0)");
                    when 1 =>
                        check(unsigned(wg_desc.wg_id_x) = 1 and unsigned(wg_desc.wg_id_y) = 0,
                              "T3: wg1 = (1,0,0)");
                    when 2 =>
                        check(unsigned(wg_desc.wg_id_x) = 0 and unsigned(wg_desc.wg_id_y) = 1,
                              "T3: wg2 = (0,1,0)");
                    when 3 =>
                        check(unsigned(wg_desc.wg_id_x) = 1 and unsigned(wg_desc.wg_id_y) = 1,
                              "T3: wg3 = (1,1,0)");
                    when others =>
                        check(false, "T3: too many workgroups");
                end case;
                check(unsigned(wg_desc.wg_id_z) = 0, "T3: wg_id_z = 0");
                -- num_waves = ceil(2*2*1 / 16) = 1
                check(wg_desc.num_waves = std_logic_vector(to_unsigned(1, 4)),
                      "T3: num_waves = 1");

                wg_ready <= '1';
                wait until rising_edge(clk);
                wg_ready <= '0';
                wg_count := wg_count + 1;

                if wg_count = 4 then
                    exit;
                end if;
            end if;
        end loop;
        check(wg_count = 4, "T3: expected 4 workgroups, got " & integer'image(wg_count));

        wait_cmd_done("T3: cmd done");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Bad magic -> fault
        -----------------------------------------------------------------
        report "Test 4: Bad magic -> fault";
        issue_dispatch(
            kernel_addr_v => x"0000000000002000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 16,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );

        -- Wait for fault_valid pulse
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_KERNEL_VALIDATION,
                      "T4: fault_reason = FAULT_KERNEL_VALIDATION");
                exit;
            end if;
            check(i < 2000, "T4: timeout waiting for fault_valid");
        end loop;

        -- Should still get cmd_ready
        wait_cmd_done("T4: cmd done after fault");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: max_regs too large -> fault
        -----------------------------------------------------------------
        report "Test 5: max_regs too large -> fault";
        issue_dispatch(
            kernel_addr_v => x"0000000000003000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 16,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );

        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_KERNEL_VALIDATION,
                      "T5: fault_reason = FAULT_KERNEL_VALIDATION");
                exit;
            end if;
            check(i < 2000, "T5: timeout waiting for fault_valid");
        end loop;

        wait_cmd_done("T5: cmd done after fault");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: shared_bytes too large -> fault
        -----------------------------------------------------------------
        report "Test 6: shared_bytes too large -> fault";
        issue_dispatch(
            kernel_addr_v => x"0000000000004000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 16,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );

        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_KERNEL_VALIDATION,
                      "T6: fault_reason = FAULT_KERNEL_VALIDATION");
                exit;
            end if;
            check(i < 2000, "T6: timeout waiting for fault_valid");
        end loop;

        wait_cmd_done("T6: cmd done after fault");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: DMA read error -> FAULT_DMA_READ_ERROR
        -----------------------------------------------------------------
        report "Test 7: DMA read error -> fault";
        inject_rd_error <= '1';
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 16,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );

        -- Wait for fault_valid pulse with FAULT_DMA_READ_ERROR
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if fault_valid = '1' then
                check(fault_reason = FAULT_DMA_READ_ERROR,
                      "T7: fault_reason = FAULT_DMA_READ_ERROR");
                exit;
            end if;
            check(i < 2000, "T7: timeout waiting for fault_valid");
        end loop;

        -- Should still get cmd_ready
        wait_cmd_done("T7: cmd done after DMA error");
        inject_rd_error <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: Partial workgroup (grid_x=48, group_x=16 → 3 WGs)
        -- This tests the precomputed ceil(grid/group) overflow fix
        -----------------------------------------------------------------
        report "Test 8: Partial workgroup (grid_x=48, group_x=16)";
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 48,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 16,
            group_y_v     => 1,
            group_z_v     => 1
        );
        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' and wg_ready = '1' then
                -- Count on handshake only
                wg_count := wg_count + 1;
            end if;
            if wg_valid = '1' then
                wg_ready <= '1';
            else
                wg_ready <= '0';
            end if;
            if cmd_ready = '1' then
                cmd_valid <= '0';
                exit;
            end if;
        end loop;
        wg_ready <= '0';
        check(wg_count = 3, "T8: 3 workgroups for grid_x=48, group_x=16, got " &
              integer'image(wg_count));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 9: Overflow: grid_x=256, group_x=256 → 1 WG
        -- 256*256 = 65536 overflows 16-bit; precomputed grid_wg_x must
        -- use ceil division, not runtime multiply.
        -----------------------------------------------------------------
        report "Test 9: Overflow grid_x=256, group_x=256 -> 1 WG";
        issue_dispatch(
            kernel_addr_v => x"0000000000001000",
            param_addr_v  => x"0000000000005000",
            desc_root_v   => x"00000100",
            grid_x_v      => 256,
            grid_y_v      => 1,
            grid_z_v      => 1,
            group_x_v     => 256,
            group_y_v     => 1,
            group_z_v     => 1
        );

        wg_count := 0;
        for i in 1 to 2000 loop
            wait until rising_edge(clk);
            if wg_valid = '1' then
                check(wg_desc.wg_id_x = x"0000",
                      "T9: wg_id_x = 0, got " & integer'image(to_integer(unsigned(wg_desc.wg_id_x))));
                check(wg_desc.wg_id_y = x"0000", "T9: wg_id_y = 0");
                check(wg_desc.wg_id_z = x"0000", "T9: wg_id_z = 0");
                wg_ready <= '1';
                wait until rising_edge(clk);
                wg_ready <= '0';
                wg_count := wg_count + 1;
                exit;
            end if;
        end loop;
        check(wg_count = 1, "T9: expected 1 workgroup, got " & integer'image(wg_count));

        wait_cmd_done("T9: cmd done");
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL COMPUTE FRONTEND TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
