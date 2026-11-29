-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_top_pipe.vhd
-- Standard: VHDL-2008
-- Full command pipeline test: doorbell -> queue_manager -> cmd_streamer ->
-- compute_frontend -> sm_cluster -> DMA -> BRAM verify.
-- Exercises the exact same path as the ECP5 megatest Phase 1.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi4lite_pkg.all;
use work.axi4_pkg.all;
use work.pci_gpu_pkg.all;

entity tb_gpu_top_pipe is
end entity tb_gpu_top_pipe;

architecture sim of tb_gpu_top_pipe is

    constant G_LANES      : positive := 4;
    constant G_WAVES      : positive := 4;
    constant G_REGS       : positive := 16;
    constant G_SHARED_MEM : positive := 4096;
    constant BRAM_ADDR_BITS : natural := 14;  -- 16KB

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- AXI4 bus (gpu_top master <-> BRAM slave)
    signal axi_m2s : axi4_m2s_t;
    signal axi_s2m : axi4_s2m_t;

    -- BRAM direct access port
    signal da_addr  : std_logic_vector(BRAM_ADDR_BITS - 1 downto 0) := (others => '0');
    signal da_wdata : std_logic_vector(7 downto 0) := (others => '0');
    signal da_wen   : std_logic := '0';
    signal da_rdata : std_logic_vector(7 downto 0);

    -- Queue load sideband
    signal qm_load_qid   : std_logic_vector(4 downto 0) := (others => '0');
    signal qm_load_desc  : queue_desc_t := QUEUE_DESC_INIT;
    signal qm_load_valid : std_logic := '0';

    -- Doorbell sideband
    signal db_ext_addr  : std_logic_vector(4 downto 0) := (others => '0');
    signal db_ext_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal db_ext_wen   : std_logic := '0';

    -- Status outputs
    signal gpu_sm0_done  : std_logic;
    signal gpu_copy_done : std_logic;
    signal gpu_fault     : std_logic;
    signal gpu_dbg_progress : std_logic_vector(3 downto 0);

    -- Constants
    type word_array_t is array (natural range <>) of std_logic_vector(31 downto 0);

    constant KOBJ_HDR : word_array_t(0 to 7) := (
        x"4B4F424A", x"00000001", x"00000100", x"00000000",
        x"00000010", x"00000000", x"00000020", x"00000000"
    );

    constant KERN1_CODE : word_array_t(0 to 5) := (
        x"00000160", x"10000270", x"00204374",
        x"00308201", x"00008133", x"00000022"
    );

    constant KERN1_EXPECT : word_array_t(0 to 3) := (
        x"00000000", x"00000001", x"00000002", x"00000003"
    );

    constant DISPATCH_CMD : word_array_t(0 to 8) := (
        x"00090020", x"00000000", x"00000000", x"00000000",
        x"00000000", x"00000000", x"00010004", x"00040001",
        x"00010001"
    );

    constant RING_SIZE : std_logic_vector(31 downto 0) := x"00000400";

begin

    clk <= not clk after 5 ns;

    u_bram : entity work.eth_bram_axi_slave
        generic map (G_ADDR_BITS => BRAM_ADDR_BITS)
        port map (
            clk      => clk,
            rst      => rst,
            axi_in   => axi_m2s,
            axi_out  => axi_s2m,
            da_addr  => da_addr,
            da_wdata => da_wdata,
            da_wen   => da_wen,
            da_rdata => da_rdata
        );

    u_gpu : entity work.gpu_top
        generic map (
            G_NUM_SM      => 1,
            G_LANES       => G_LANES,
            G_WAVES       => G_WAVES,
            G_REGS        => G_REGS,
            G_SHARED_MEM  => G_SHARED_MEM,
            G_ENABLE_GFX  => false
        )
        port map (
            clk             => clk,
            rst             => rst,
            s_axi_in        => AXIL_SLAVE_IN_INIT,
            s_axi_out       => open,
            m_axi_out       => axi_m2s,
            m_axi_in        => axi_s2m,
            msi_axi_out     => open,
            cfg_rdata        => open,
            bar0_base        => open,
            bar0_enabled     => open,
            bus_master_en    => open,
            vid_hsync        => open,
            vid_vsync        => open,
            vid_active       => open,
            vid_pixel        => open,
            irq              => open,
            qm_load_qid     => qm_load_qid,
            qm_load_desc    => qm_load_desc,
            qm_load_valid   => qm_load_valid,
            db_ext_addr      => db_ext_addr,
            db_ext_wdata     => db_ext_wdata,
            db_ext_wen       => db_ext_wen,
            sm0_done_out     => gpu_sm0_done,
            copy_done_out    => gpu_copy_done,
            fault_out        => gpu_fault,
            dbg_progress     => gpu_dbg_progress,
            sm0_dbg_state    => open
        );

    stim : process
        variable rd_val : std_logic_vector(31 downto 0);
        variable w      : std_logic_vector(31 downto 0);

        -- Write one byte to BRAM via DA port
        procedure da_write_byte(addr : natural; data : std_logic_vector(7 downto 0)) is
        begin
            da_addr  <= std_logic_vector(to_unsigned(addr, BRAM_ADDR_BITS));
            da_wdata <= data;
            da_wen   <= '1';
            wait until rising_edge(clk);
            da_wen <= '0';
        end procedure;

        -- Write a 32-bit word to BRAM at given byte address (little-endian)
        procedure da_write_word(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            da_write_byte(addr + 0, data( 7 downto  0));
            da_write_byte(addr + 1, data(15 downto  8));
            da_write_byte(addr + 2, data(23 downto 16));
            da_write_byte(addr + 3, data(31 downto 24));
        end procedure;

        -- Read a 32-bit word from BRAM via DA port (little-endian)
        procedure da_read_word(addr : natural; result : out std_logic_vector(31 downto 0)) is
        begin
            for b in 0 to 3 loop
                da_addr <= std_logic_vector(to_unsigned(addr + b, BRAM_ADDR_BITS));
                da_wen  <= '0';
                wait until rising_edge(clk);
                wait until rising_edge(clk);  -- 1-cycle BRAM latency
                w(b*8+7 downto b*8) := da_rdata;
            end loop;
            result := w;
        end procedure;

    begin
        rst <= '1';
        wait for 50 ns;
        rst <= '0';
        for i in 1 to 5 loop wait until rising_edge(clk); end loop;

        report "=== Phase 1: Full Pipeline Test ===" severity note;

        -----------------------------------------------------------------
        -- Load queue 0 descriptor (GFXC)
        -----------------------------------------------------------------
        report "Loading queue 0 descriptor (GFXC)..." severity note;
        qm_load_qid <= "00000";
        qm_load_desc.ring_base <= x"0000000000000400";
        qm_load_desc.ring_size <= RING_SIZE;
        qm_load_desc.q_flags   <= x"00000101"; -- ENABLE | CLASS_GFXC
        qm_load_desc.rptr      <= (others => '0');
        qm_load_desc.wptr      <= (others => '0');
        qm_load_desc.doorbell_seq <= (others => '0');
        qm_load_desc.fence_addr   <= (others => '0');
        qm_load_desc.user_data    <= (others => '0');
        qm_load_valid <= '1';
        wait until rising_edge(clk);
        qm_load_valid <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------
        -- Load kernel header to BRAM[0x0000]
        -----------------------------------------------------------------
        report "Loading kernel header..." severity note;
        for i in 0 to 7 loop
            da_write_word(i * 4, KOBJ_HDR(i));
        end loop;

        -----------------------------------------------------------------
        -- Load kernel code to BRAM[0x0020]
        -----------------------------------------------------------------
        report "Loading kernel code..." severity note;
        for i in 0 to KERN1_CODE'length - 1 loop
            da_write_word(16#20# + i * 4, KERN1_CODE(i));
        end loop;

        -----------------------------------------------------------------
        -- Clear output buffer at BRAM[0x0100]
        -----------------------------------------------------------------
        report "Clearing output buffer..." severity note;
        for i in 0 to G_LANES - 1 loop
            da_write_word(16#100# + i * 4, x"00000000");
        end loop;

        -----------------------------------------------------------------
        -- Load DISPATCH command to ring at BRAM[0x0400]
        -----------------------------------------------------------------
        report "Loading DISPATCH command to ring..." severity note;
        for i in 0 to 8 loop
            da_write_word(16#400# + i * 4, DISPATCH_CMD(i));
        end loop;

        for i in 1 to 5 loop wait until rising_edge(clk); end loop;

        -----------------------------------------------------------------
        -- Fire doorbell: queue 0, wptr = 36 (9 DWORDs)
        -----------------------------------------------------------------
        report "Firing doorbell..." severity note;
        db_ext_addr  <= "00000";
        db_ext_wdata <= std_logic_vector(to_unsigned(36, 32));
        db_ext_wen   <= '1';
        wait until rising_edge(clk);
        db_ext_wen <= '0';

        -----------------------------------------------------------------
        -- Wait for SM completion (max 50000 cycles)
        -----------------------------------------------------------------
        report "Waiting for SM completion..." severity note;
        for i in 0 to 49999 loop
            wait until rising_edge(clk);
            if gpu_fault = '1' then
                report "FAULT detected at cycle " & integer'image(i) &
                       " progress=" & to_hstring(gpu_dbg_progress) severity failure;
            end if;
            if gpu_sm0_done = '1' then
                report "SM done at cycle " & integer'image(i) &
                       " progress=" & to_hstring(gpu_dbg_progress) severity note;
                exit;
            end if;
            -- Progress monitoring
            if i mod 1000 = 0 and i > 0 then
                report "  cycle " & integer'image(i) &
                       " progress=" & to_hstring(gpu_dbg_progress) severity note;
            end if;
        end loop;

        assert gpu_sm0_done = '1'
            report "TIMEOUT: SM never completed. progress=" &
                   to_hstring(gpu_dbg_progress) severity failure;

        for i in 1 to 10 loop wait until rising_edge(clk); end loop;

        -----------------------------------------------------------------
        -- Verify output: BRAM[0x0100..0x010F] should be {0,1,2,3}
        -----------------------------------------------------------------
        report "Verifying output..." severity note;
        for i in 0 to G_LANES - 1 loop
            da_read_word(16#100# + i * 4, rd_val);
            report "  word " & integer'image(i) &
                   ": got " & to_hstring(rd_val) &
                   " expected " & to_hstring(KERN1_EXPECT(i)) severity note;
            assert rd_val = KERN1_EXPECT(i)
                report "MISMATCH at word " & integer'image(i) &
                       ": got " & to_hstring(rd_val) &
                       " expected " & to_hstring(KERN1_EXPECT(i))
                severity error;
        end loop;

        report "=== ALL GPU TOP PIPE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
