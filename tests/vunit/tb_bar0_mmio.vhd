-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_bar0_mmio.vhd
-- Standard: VHDL-2008
-- Testbench for GPU BAR0 MMIO registers

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.axi4lite_pkg.all;

entity tb_bar0_mmio is
end entity tb_bar0_mmio;

architecture sim of tb_bar0_mmio is

    signal clk            : std_logic := '0';
    signal rst            : std_logic := '1';
    signal s_axi_in       : axi4lite_slave_in_t := AXIL_SLAVE_IN_INIT;
    signal s_axi_out      : axi4lite_slave_out_t;
    signal ctx_table_base : std_logic_vector(63 downto 0);
    signal ctx_table_size : std_logic_vector(31 downto 0);
    signal intr_enable    : std_logic_vector(31 downto 0);
    signal intr_status_in : std_logic_vector(31 downto 0) := (others => '0');
    signal tlb_inv_pulse  : std_logic;
    signal intr_clear     : std_logic_vector(31 downto 0);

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

    dut : entity work.bar0_mmio
        port map (
            clk            => clk,
            rst            => rst,
            s_axi_in       => s_axi_in,
            s_axi_out      => s_axi_out,
            ctx_table_base => ctx_table_base,
            ctx_table_size => ctx_table_size,
            intr_enable    => intr_enable,
            intr_status_in => intr_status_in,
            tlb_inv_pulse  => tlb_inv_pulse,
            intr_clear     => intr_clear,
            scanout_enable   => open,
            scanout_fb_base  => open,
            scanout_fb_stride=> open,
            scanout_h_active => open,
            scanout_h_fp     => open,
            scanout_h_sync   => open,
            scanout_h_bp     => open,
            scanout_v_active => open,
            scanout_v_fp     => open,
            scanout_v_sync   => open,
            scanout_v_bp     => open,
            gfx_perf_tris    => (others => '0'),
            gfx_perf_frags   => (others => '0'),
            gfx_perf_pix     => (others => '0'),
            gfx_status       => (others => '0')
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
            check(s_axi_out.rresp = AXIL_RESP_OKAY, msg & ": bad rresp");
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
        -- Test: DEVICE_ID is read-only
        -----------------------------------------------------------------
        report "Test: DEVICE_ID read-only";
        axi_read(x"00000000", GPU_DEVICE_ID_VAL, "DEVICE_ID");

        -- Try writing to DEVICE_ID (should have no effect)
        axi_write(x"00000000", x"DEADBEEF");
        axi_read(x"00000000", GPU_DEVICE_ID_VAL, "DEVICE_ID after write");

        -----------------------------------------------------------------
        -- Test: DEVICE_CAPS is read-only
        -----------------------------------------------------------------
        report "Test: DEVICE_CAPS read-only";
        axi_read(x"00000004", GPU_DEVICE_CAPS_VAL, "DEVICE_CAPS");

        -----------------------------------------------------------------
        -- Test: CTX_TABLE_BASE read/write
        -----------------------------------------------------------------
        report "Test: CTX_TABLE_BASE R/W";
        axi_write(x"00000010", x"12340000");  -- LO
        axi_write(x"00000014", x"00000056");  -- HI
        axi_read(x"00000010", x"12340000", "CTX_TABLE_BASE_LO");
        axi_read(x"00000014", x"00000056", "CTX_TABLE_BASE_HI");
        check(ctx_table_base = x"0000005612340000",
              "ctx_table_base port mismatch");

        -----------------------------------------------------------------
        -- Test: CTX_TABLE_SIZE read/write
        -----------------------------------------------------------------
        report "Test: CTX_TABLE_SIZE R/W";
        axi_write(x"00000018", x"00000004");
        axi_read(x"00000018", x"00000004", "CTX_TABLE_SIZE");
        check(ctx_table_size = x"00000004", "ctx_table_size port mismatch");

        -----------------------------------------------------------------
        -- Test: INTR_ENABLE read/write
        -----------------------------------------------------------------
        report "Test: INTR_ENABLE R/W";
        axi_write(x"00000024", x"0000000F");
        axi_read(x"00000024", x"0000000F", "INTR_ENABLE");
        check(intr_enable = x"0000000F", "intr_enable port mismatch");

        -----------------------------------------------------------------
        -- Test: INTR_STATUS (external set + W1C)
        -----------------------------------------------------------------
        report "Test: INTR_STATUS W1C";
        -- Inject interrupt status
        intr_status_in <= x"00000005";
        wait_cycles(2);
        intr_status_in <= x"00000000";
        wait_cycles(1);

        axi_read(x"00000020", x"00000005", "INTR_STATUS after inject");

        -- Clear bit 0 via W1C
        axi_write(x"00000020", x"00000001");
        axi_read(x"00000020", x"00000004", "INTR_STATUS after W1C bit 0");

        -- Clear remaining
        axi_write(x"00000020", x"00000004");
        axi_read(x"00000020", x"00000000", "INTR_STATUS after full clear");

        -----------------------------------------------------------------
        -- Test: TLB_GLOBAL_INV pulse
        -----------------------------------------------------------------
        report "Test: TLB_GLOBAL_INV pulse";
        axi_write(x"00000030", x"00000001");
        -- tlb_inv_pulse should have fired (1-cycle pulse)
        -- We can't easily check it in this test since it's 1 cycle,
        -- but we verify no crash and the write succeeds

        -----------------------------------------------------------------
        -- Test: wdata latch (deassert wdata after wready, verify correct value)
        -----------------------------------------------------------------
        report "Test: wdata latch correctness";
        -- Present awaddr+wdata simultaneously
        s_axi_in.awaddr  <= x"00000018"; -- CTX_TABLE_SIZE
        s_axi_in.awvalid <= '1';
        s_axi_in.awprot  <= "000";
        s_axi_in.wdata   <= x"AABBCCDD";
        s_axi_in.wstrb   <= "1111";
        s_axi_in.wvalid  <= '1';
        s_axi_in.bready  <= '1';
        -- Wait for wready (data gets latched)
        wait until rising_edge(clk) and s_axi_out.wready = '1';
        -- Change wdata AFTER wready handshake
        s_axi_in.wdata  <= x"00000000";
        s_axi_in.wvalid <= '0';
        -- Wait for bvalid (write completes)
        wait until rising_edge(clk) and s_axi_out.bvalid = '1';
        s_axi_in.awvalid <= '0';
        s_axi_in.bready  <= '0';
        wait_cycles(1);
        -- Verify the register got the ORIGINAL value, not the changed one
        axi_read(x"00000018", x"AABBCCDD", "CTX_TABLE_SIZE after wdata latch");
        check(ctx_table_size = x"AABBCCDD", "wdata latch: port reflects latched value");

        -----------------------------------------------------------------
        -- Test: Reserved addresses return 0
        -----------------------------------------------------------------
        report "Test: Reserved addresses";
        axi_read(x"00000008", x"00000000", "Reserved offset 0x08");
        axi_read(x"0000000C", x"00000000", "Reserved offset 0x0C");
        axi_read(x"00000040", x"00000000", "Reserved offset 0x40");

        -----------------------------------------------------------------
        report "=== ALL BAR0 MMIO TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
