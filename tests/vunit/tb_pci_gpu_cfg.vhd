-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_pci_gpu_cfg.vhd
-- Standard: VHDL-2008
-- Testbench for GPU PCIe Type 0 config space

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.pci_gpu_pkg.all;

entity tb_pci_gpu_cfg is
end entity tb_pci_gpu_cfg;

architecture sim of tb_pci_gpu_cfg is

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal cfg_addr     : std_logic_vector(7 downto 0) := (others => '0');
    signal cfg_wdata    : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_wen      : std_logic := '0';
    signal cfg_be       : std_logic_vector(3 downto 0) := "1111";
    signal cfg_rdata    : std_logic_vector(31 downto 0);
    signal cfg_ren      : std_logic := '0';
    signal bar0_base    : std_logic_vector(63 downto 0);
    signal bar0_enabled : std_logic;
    signal bus_master_en: std_logic;
    signal msix_enable  : std_logic;
    signal msix_func_mask: std_logic;
    signal irq_pending  : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    procedure wait_cycles(n : natural) is
    begin
        for i in 1 to n loop
            wait until rising_edge(clk);
        end loop;
    end procedure;

    procedure cfg_read(addr : natural; signal r : out std_logic_vector(7 downto 0);
                       signal ren : out std_logic) is
    begin
        r <= std_logic_vector(to_unsigned(addr, 8));
        ren <= '1';
        wait until rising_edge(clk);
        ren <= '0';
        wait until rising_edge(clk);
    end procedure;

begin

    clk <= not clk after 5 ns;

    dut : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID         => x"1234",
            G_DEVICE_ID         => x"0200",
            G_REVISION          => x"01",
            G_CLASS_CODE        => x"030200",
            G_SUBSYS_VENDOR     => x"1234",
            G_SUBSYS_ID         => x"0001",
            G_BAR0_MASK         => x"FFFF0000",
            G_BAR0_IS_64BIT     => true,
            G_NUM_MSIX_VECTORS  => 4,
            G_MSIX_CAP_OFFSET   => 16#50#,
            G_MSIX_NEXT_CAP     => 16#60#,
            G_MSIX_TABLE_OFFSET => 16#2000#,
            G_MSIX_PBA_OFFSET   => 16#3000#,
            G_HAS_PM_CAP        => true,
            G_PM_CAP_OFFSET     => 16#60#,
            G_CAP_PTR           => 16#50#
        )
        port map (
            clk            => clk,
            rst            => rst,
            cfg_addr       => cfg_addr,
            cfg_wdata      => cfg_wdata,
            cfg_wen        => cfg_wen,
            cfg_ren        => cfg_ren,
            cfg_be         => cfg_be,
            cfg_rdata      => cfg_rdata,
            bar0_base      => bar0_base,
            bar0_enabled   => bar0_enabled,
            bar2_base      => open,
            bar2_enabled   => open,
            cmd_mem_en     => open,
            bus_master_en  => bus_master_en,
            intx_disable   => open,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            irq_pending    => irq_pending
        );

    stim : process
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Vendor/Device ID
        -----------------------------------------------------------------
        report "Test: Vendor/Device ID";
        cfg_addr <= x"00"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(15 downto 0) = GPU_VENDOR_ID,
              "Vendor ID mismatch: got " & to_hstring(cfg_rdata(15 downto 0)));
        check(cfg_rdata(31 downto 16) = GPU_DEVICE_ID,
              "Device ID mismatch: got " & to_hstring(cfg_rdata(31 downto 16)));

        -----------------------------------------------------------------
        -- Test: Class Code
        -----------------------------------------------------------------
        report "Test: Class Code";
        cfg_addr <= x"08"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(31 downto 8) = GPU_CLASS_CODE,
              "Class code mismatch: got " & to_hstring(cfg_rdata(31 downto 8)));
        check(cfg_rdata(7 downto 0) = GPU_REVISION_ID,
              "Revision ID mismatch");

        -----------------------------------------------------------------
        -- Test: BAR0 sizing (write all 1s, read back mask)
        -----------------------------------------------------------------
        report "Test: BAR0 sizing";
        cfg_addr <= x"10";
        cfg_wdata <= x"FFFFFFFF";
        cfg_wen <= '1';
        cfg_be <= "1111";
        wait until rising_edge(clk);
        cfg_wen <= '0';
        wait until rising_edge(clk);

        -- Read back
        cfg_addr <= x"10"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata = (GPU_BAR0_MASK or x"00000004"),
              "BAR0 sizing mismatch: got " & to_hstring(cfg_rdata) &
              " expected " & to_hstring(GPU_BAR0_MASK or x"00000004"));

        -- Write address to BAR0
        cfg_addr <= x"10";
        cfg_wdata <= x"80010000";
        cfg_wen <= '1';
        wait until rising_edge(clk);
        cfg_wen <= '0';
        wait until rising_edge(clk);

        -- Read back BAR0 (should have type bits)
        cfg_addr <= x"10"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        -- Check 64-bit type (bits 2:1 = "10")
        check(cfg_rdata(2 downto 1) = "10",
              "BAR0 type not 64-bit: got " & to_hstring(cfg_rdata));

        -----------------------------------------------------------------
        -- Test: Capability pointer chain
        -----------------------------------------------------------------
        report "Test: Capability pointer";
        cfg_addr <= x"34"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(7 downto 0) = x"50",
              "Cap pointer mismatch: got " & to_hstring(cfg_rdata(7 downto 0)));

        -- MSI-X cap header
        cfg_addr <= x"50"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(7 downto 0) = MSIX_CAP_ID,
              "MSI-X cap ID mismatch");
        check(cfg_rdata(15 downto 8) = x"60",
              "MSI-X next ptr mismatch");
        -- Table size = 3 (4 vectors - 1) in bits 26:16
        check(cfg_rdata(26 downto 16) = std_logic_vector(to_unsigned(3, 11)),
              "MSI-X table size mismatch: got " &
              to_hstring(cfg_rdata(26 downto 16)));

        -- PM cap header
        cfg_addr <= x"60"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(7 downto 0) = PM_CAP_ID,
              "PM cap ID mismatch");
        check(cfg_rdata(15 downto 8) = x"00",
              "PM next ptr should be 0 (end of chain)");

        -----------------------------------------------------------------
        -- Test: MSI-X enable
        -----------------------------------------------------------------
        report "Test: MSI-X enable";
        check(msix_enable = '0', "MSI-X should be disabled after reset");

        -- Enable MSI-X (bit 31 of MSI-X cap register)
        cfg_addr <= x"50";
        cfg_wdata <= x"80000000";
        cfg_be <= "1000";  -- Write only byte 3
        cfg_wen <= '1';
        wait until rising_edge(clk);
        cfg_wen <= '0';
        wait until rising_edge(clk);
        check(msix_enable = '1', "MSI-X should be enabled after write");

        -----------------------------------------------------------------
        -- Test: Command register (bus master, memory space)
        -----------------------------------------------------------------
        report "Test: Command register";
        check(bar0_enabled = '0', "BAR0 should be disabled after reset");
        check(bus_master_en = '0', "Bus master should be disabled");

        cfg_addr <= x"04";
        cfg_wdata <= x"00000006";  -- Mem space + bus master
        cfg_be <= "0001";
        cfg_wen <= '1';
        wait until rising_edge(clk);
        cfg_wen <= '0';
        wait until rising_edge(clk);
        check(bar0_enabled = '1', "BAR0 should be enabled");
        check(bus_master_en = '1', "Bus master should be enabled");

        -----------------------------------------------------------------
        -- Test: RO registers (write should have no effect)
        -----------------------------------------------------------------
        report "Test: RO registers";
        cfg_addr <= x"00";
        cfg_wdata <= x"DEADBEEF";
        cfg_wen <= '1';
        wait until rising_edge(clk);
        cfg_wen <= '0';
        wait until rising_edge(clk);

        cfg_addr <= x"00"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(15 downto 0) = GPU_VENDOR_ID,
              "Vendor ID should be read-only");

        -----------------------------------------------------------------
        report "=== ALL PCI GPU CFG TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
