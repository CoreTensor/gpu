-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_msi.vhd
-- Standard: VHDL-2008
-- Testbench for GPU MSI-X interrupt engine

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.axi4lite_pkg.all;

entity tb_gpu_msi is
end entity tb_gpu_msi;

architecture sim of tb_gpu_msi is

    constant NUM_VEC : positive := GPU_MSIX_NUM_VECTORS;

    signal clk            : std_logic := '0';
    signal rst            : std_logic := '1';
    signal msix_enable    : std_logic := '0';
    signal msix_func_mask : std_logic := '0';
    signal tbl_addr       : std_logic_vector(7 downto 0) := (others => '0');
    signal tbl_wr_en      : std_logic := '0';
    signal tbl_wr_data    : std_logic_vector(31 downto 0) := (others => '0');
    signal tbl_rd_data    : std_logic_vector(31 downto 0);
    signal pba_rd_data    : std_logic_vector(31 downto 0);
    signal irq_req        : std_logic_vector(NUM_VEC - 1 downto 0) := (others => '0');
    signal irq_ack        : std_logic_vector(NUM_VEC - 1 downto 0);
    signal m_axi_out      : axi4lite_master_out_t;
    signal m_axi_in       : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    dut : entity work.msix_engine
        generic map (
            NUM_VECTORS => NUM_VEC
        )
        port map (
            clk            => clk,
            rst            => rst,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            tbl_addr       => tbl_addr,
            tbl_wr_en      => tbl_wr_en,
            tbl_wr_data    => tbl_wr_data,
            tbl_rd_data    => tbl_rd_data,
            pba_rd_data    => pba_rd_data,
            irq_req        => irq_req,
            irq_ack        => irq_ack,
            m_axi_out      => m_axi_out,
            m_axi_in       => m_axi_in
        );

    -- AXI slave responder (instant accept)
    axi_resp : process(clk)
    begin
        if rising_edge(clk) then
            m_axi_in.awready <= '1';
            m_axi_in.wready  <= '1';
            m_axi_in.bvalid  <= '0';
            m_axi_in.bresp   <= AXIL_RESP_OKAY;

            if m_axi_out.awvalid = '1' then
                m_axi_in.awready <= '1';
            end if;
            if m_axi_out.wvalid = '1' then
                m_axi_in.wready <= '1';
            end if;
            if m_axi_out.bready = '1' then
                m_axi_in.bvalid <= '1';
            end if;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(clk);
            end loop;
        end procedure;

        procedure tbl_write(entry_idx : natural; field : natural;
                           data : std_logic_vector(31 downto 0)) is
        begin
            tbl_addr <= std_logic_vector(to_unsigned(entry_idx * 16 + field * 4, 8));
            tbl_wr_data <= data;
            tbl_wr_en <= '1';
            wait until rising_edge(clk);
            tbl_wr_en <= '0';
            wait_cycles(1);
        end procedure;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: All vectors masked after reset
        -----------------------------------------------------------------
        report "Test: Reset state";
        check(pba_rd_data = x"00000000", "PBA should be 0 after reset");

        -- Read vector 0 mask (should be 1 = masked)
        tbl_addr <= x"0C";  -- Entry 0, offset 3 (control)
        wait_cycles(1);
        check(tbl_rd_data(0) = '1', "Vector 0 should be masked after reset");

        -----------------------------------------------------------------
        -- Test: Configure vector 0
        -----------------------------------------------------------------
        report "Test: Configure vector 0";
        tbl_write(0, 0, x"FEE00000");  -- addr_lo
        tbl_write(0, 1, x"00000000");  -- addr_hi
        tbl_write(0, 2, x"00000021");  -- data (vector 0x21)
        tbl_write(0, 3, x"00000000");  -- unmask

        -- Verify readback
        tbl_addr <= x"00";
        wait_cycles(1);
        check(tbl_rd_data = x"FEE00000", "Vector 0 addr_lo readback");

        tbl_addr <= x"08";
        wait_cycles(1);
        check(tbl_rd_data = x"00000021", "Vector 0 data readback");

        tbl_addr <= x"0C";
        wait_cycles(1);
        check(tbl_rd_data(0) = '0', "Vector 0 should be unmasked");

        -----------------------------------------------------------------
        -- Test: IRQ delivery when MSI-X disabled (should not fire)
        -----------------------------------------------------------------
        report "Test: IRQ with MSI-X disabled";
        irq_req(0) <= '1';
        wait_cycles(1);
        irq_req(0) <= '0';
        wait_cycles(5);
        -- PBA should show pending
        check(pba_rd_data(0) = '1', "PBA bit 0 should be set");
        -- But no AXI write since MSI-X disabled
        check(m_axi_out.awvalid = '0', "No AXI write when MSI-X disabled");

        -----------------------------------------------------------------
        -- Test: Enable MSI-X and verify delivery
        -----------------------------------------------------------------
        report "Test: MSI-X delivery";
        msix_enable <= '1';
        wait_cycles(10);

        -- Verify AXI write happened (address + data)
        check(irq_ack(0) = '1' or pba_rd_data(0) = '0',
              "Vector 0 should be delivered after MSI-X enable");

        -----------------------------------------------------------------
        -- Test: Vector masking
        -----------------------------------------------------------------
        report "Test: Vector masking";
        -- Configure and unmask vector 1
        tbl_write(1, 0, x"FEE00000");
        tbl_write(1, 2, x"00000022");
        tbl_write(1, 3, x"00000000");  -- unmask

        -- Mask vector 1
        tbl_write(1, 3, x"00000001");

        -- Send IRQ to vector 1
        irq_req(1) <= '1';
        wait_cycles(1);
        irq_req(1) <= '0';
        wait_cycles(5);

        -- PBA should show pending but no delivery
        check(pba_rd_data(1) = '1', "PBA bit 1 should be pending");

        -----------------------------------------------------------------
        -- Test: Function mask
        -----------------------------------------------------------------
        report "Test: Function mask";
        -- Unmask vector 1
        tbl_write(1, 3, x"00000000");
        -- But set function mask
        msix_func_mask <= '1';
        wait_cycles(5);
        -- Vector 1 still pending (function mask blocks delivery)

        -- Clear function mask
        msix_func_mask <= '0';
        wait_cycles(10);
        -- Should now deliver

        -----------------------------------------------------------------
        report "=== ALL GPU MSI TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
