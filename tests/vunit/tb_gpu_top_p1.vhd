-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_top_p1.vhd
-- Standard: VHDL-2008
-- Phase 1 integration test: PCI config + MMIO register access through gpu_top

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

entity tb_gpu_top_p1 is
end entity tb_gpu_top_p1;

architecture sim of tb_gpu_top_p1 is

    signal clk         : std_logic := '0';
    signal rst         : std_logic := '1';

    -- AXI4-Lite slave (MMIO)
    signal s_axi_in    : axi4lite_slave_in_t := AXIL_SLAVE_IN_INIT;
    signal s_axi_out   : axi4lite_slave_out_t;

    -- AXI4 64-bit master (DMA)
    signal m_axi_out   : axi4_m2s_t;
    signal m_axi_in    : axi4_s2m_t := AXI4_S2M_INIT;

    -- MSI AXI-Lite master
    signal msi_axi_out : axi4lite_master_out_t;
    signal msi_axi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    -- PCI config
    signal cfg_addr    : std_logic_vector(7 downto 0) := (others => '0');
    signal cfg_wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_wen     : std_logic := '0';
    signal cfg_be      : std_logic_vector(3 downto 0) := "1111";
    signal cfg_rdata   : std_logic_vector(31 downto 0);
    signal cfg_ren     : std_logic := '0';

    signal irq         : std_logic;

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

begin

    clk <= not clk after 5 ns;

    dut : entity work.gpu_top
        port map (
            clk         => clk,
            rst         => rst,
            s_axi_in    => s_axi_in,
            s_axi_out   => s_axi_out,
            m_axi_out   => m_axi_out,
            m_axi_in    => m_axi_in,
            msi_axi_out => msi_axi_out,
            msi_axi_in  => msi_axi_in,
            cfg_addr    => cfg_addr,
            cfg_wdata   => cfg_wdata,
            cfg_wen     => cfg_wen,
            cfg_be      => cfg_be,
            cfg_rdata   => cfg_rdata,
            cfg_ren     => cfg_ren,
            irq         => irq
        );

    stim : process
        procedure axi_write(addr : std_logic_vector(31 downto 0);
                           data : std_logic_vector(31 downto 0)) is
        begin
            s_axi_in.awaddr  <= addr;
            s_axi_in.awvalid <= '1';
            s_axi_in.awprot  <= "000";
            s_axi_in.wdata   <= data;
            s_axi_in.wstrb   <= "1111";
            s_axi_in.wvalid  <= '1';
            s_axi_in.bready  <= '1';
            wait until rising_edge(clk) and s_axi_out.bvalid = '1';
            s_axi_in.awvalid <= '0';
            s_axi_in.wvalid  <= '0';
            s_axi_in.bready  <= '0';
            wait_cycles(1);
        end procedure;

        procedure axi_read(addr     : std_logic_vector(31 downto 0);
                          expected : std_logic_vector(31 downto 0);
                          msg      : string) is
        begin
            s_axi_in.araddr  <= addr;
            s_axi_in.arvalid <= '1';
            s_axi_in.arprot  <= "000";
            s_axi_in.rready  <= '1';
            wait until rising_edge(clk) and s_axi_out.rvalid = '1';
            check(s_axi_out.rdata = expected,
                  msg & ": got " & to_hstring(s_axi_out.rdata) &
                  " expected " & to_hstring(expected));
            s_axi_in.arvalid <= '0';
            s_axi_in.rready  <= '0';
            wait_cycles(1);
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: PCI config read through gpu_top
        -----------------------------------------------------------------
        report "Test: PCI config via gpu_top";
        cfg_addr <= x"00"; cfg_ren <= '1';
        wait until rising_edge(clk);
        cfg_ren <= '0';
        wait until rising_edge(clk);
        check(cfg_rdata(15 downto 0) = GPU_VENDOR_ID,
              "PCI Vendor ID via gpu_top");
        check(cfg_rdata(31 downto 16) = GPU_DEVICE_ID,
              "PCI Device ID via gpu_top");

        -----------------------------------------------------------------
        -- Test: MMIO DEVICE_ID via AXI-Lite
        -----------------------------------------------------------------
        report "Test: MMIO DEVICE_ID via gpu_top";
        axi_read(x"00000000", GPU_DEVICE_ID_VAL, "DEVICE_ID via gpu_top");

        -----------------------------------------------------------------
        -- Test: MMIO DEVICE_CAPS
        -----------------------------------------------------------------
        report "Test: MMIO DEVICE_CAPS via gpu_top";
        axi_read(x"00000004", GPU_DEVICE_CAPS_VAL, "DEVICE_CAPS via gpu_top");

        -----------------------------------------------------------------
        -- Test: Write/read CTX_TABLE_BASE through gpu_top
        -----------------------------------------------------------------
        report "Test: CTX_TABLE_BASE via gpu_top";
        axi_write(x"00000010", x"ABCD0000");
        axi_write(x"00000014", x"00000012");
        axi_read(x"00000010", x"ABCD0000", "CTX_TABLE_BASE_LO");
        axi_read(x"00000014", x"00000012", "CTX_TABLE_BASE_HI");

        -----------------------------------------------------------------
        -- Test: DMA master is idle in Phase 1
        -----------------------------------------------------------------
        report "Test: DMA master idle";
        check(m_axi_out.awvalid = '0', "DMA AW should be idle");
        check(m_axi_out.arvalid = '0', "DMA AR should be idle");
        check(m_axi_out.wvalid = '0', "DMA W should be idle");

        -----------------------------------------------------------------
        -- Test: IRQ initially low
        -----------------------------------------------------------------
        report "Test: IRQ low after reset";
        check(irq = '0', "IRQ should be low with no interrupts");

        -----------------------------------------------------------------
        report "=== ALL GPU TOP P1 TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
