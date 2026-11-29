-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- pci_gpu_pkg.vhd
-- Standard: VHDL-2008
-- PCIe configuration constants for GPU (MSI-X, 64-bit BAR0 64KB)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package pci_gpu_pkg is

    ---------------------------------------------------------------------------
    -- Device Identification
    ---------------------------------------------------------------------------
    constant GPU_VENDOR_ID      : std_logic_vector(15 downto 0) := x"1234";
    constant GPU_DEVICE_ID      : std_logic_vector(15 downto 0) := x"0200";
    constant GPU_REVISION_ID    : std_logic_vector(7 downto 0)  := x"01";
    constant GPU_SUBSYS_VENDOR  : std_logic_vector(15 downto 0) := x"1234";
    constant GPU_SUBSYS_ID      : std_logic_vector(15 downto 0) := x"0001";

    ---------------------------------------------------------------------------
    -- Class Code: Display Controller / 3D Controller / Vendor-specific
    -- 03 = Display, 02 = 3D Controller, 00 = vendor-specific
    ---------------------------------------------------------------------------
    constant GPU_CLASS_CODE     : std_logic_vector(23 downto 0) := x"030200";

    ---------------------------------------------------------------------------
    -- BAR0: Memory, 64-bit, Non-prefetchable, 64KB
    ---------------------------------------------------------------------------
    constant GPU_BAR0_TYPE      : std_logic_vector(3 downto 0) := "0100"; -- 64-bit memory
    constant GPU_BAR0_SIZE      : natural := 65536; -- 64KB
    constant GPU_BAR0_MASK      : std_logic_vector(31 downto 0) := x"FFFF0000"; -- 64KB alignment

    ---------------------------------------------------------------------------
    -- Configuration Space Register Offsets (Type 0 Header, byte addresses)
    ---------------------------------------------------------------------------
    constant PCI_CFG_VENDOR_ID  : natural := 16#00#;
    constant PCI_CFG_COMMAND    : natural := 16#04#;
    constant PCI_CFG_REV_ID     : natural := 16#08#;
    constant PCI_CFG_CACHE_LINE : natural := 16#0C#;
    constant PCI_CFG_BAR0       : natural := 16#10#;
    constant PCI_CFG_BAR1       : natural := 16#14#;  -- BAR0 upper 32 bits
    constant PCI_CFG_BAR2       : natural := 16#18#;
    constant PCI_CFG_BAR3       : natural := 16#1C#;
    constant PCI_CFG_BAR4       : natural := 16#20#;
    constant PCI_CFG_BAR5       : natural := 16#24#;
    constant PCI_CFG_SUBSYS_VID : natural := 16#2C#;
    constant PCI_CFG_CAP_PTR    : natural := 16#34#;
    constant PCI_CFG_INT_LINE   : natural := 16#3C#;

    ---------------------------------------------------------------------------
    -- Capability Offsets
    ---------------------------------------------------------------------------
    constant GPU_MSIX_CAP_OFFSET : natural := 16#50#;
    constant GPU_PM_CAP_OFFSET   : natural := 16#60#;

    ---------------------------------------------------------------------------
    -- Command Register Bits
    ---------------------------------------------------------------------------
    constant PCI_CMD_IO_SPACE    : natural := 0;
    constant PCI_CMD_MEM_SPACE   : natural := 1;
    constant PCI_CMD_BUS_MASTER  : natural := 2;
    constant PCI_CMD_INT_DISABLE : natural := 10;

    ---------------------------------------------------------------------------
    -- MSI-X Capability
    ---------------------------------------------------------------------------
    constant MSIX_CAP_ID        : std_logic_vector(7 downto 0) := x"11";
    constant GPU_MSIX_TABLE_SIZE: natural := 4;  -- 4 vectors (0-3)

    ---------------------------------------------------------------------------
    -- Power Management Capability
    ---------------------------------------------------------------------------
    constant PM_CAP_ID          : std_logic_vector(7 downto 0) := x"01";

end package pci_gpu_pkg;
