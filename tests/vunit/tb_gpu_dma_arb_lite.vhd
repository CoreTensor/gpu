-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_dma_arb_lite.vhd
-- Standard: VHDL-2008
-- Unit tests for gpu_dma_arb_lite: minimal 2-read/1-write DMA arbiter.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi_dma_pkg.all;

entity tb_gpu_dma_arb_lite is
end entity tb_gpu_dma_arb_lite;

architecture sim of tb_gpu_dma_arb_lite is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal rd_a_req  : dma_rd_req_t  := DMA_RD_REQ_INIT;
    signal rd_a_resp : dma_rd_resp_t;
    signal rd_b_req  : dma_rd_req_t  := DMA_RD_REQ_INIT;
    signal rd_b_resp : dma_rd_resp_t;
    signal wr_req  : dma_wr_req_t  := DMA_WR_REQ_INIT;
    signal wr_data : dma_wr_data_t := DMA_WR_DATA_INIT;
    signal wr_resp : dma_wr_resp_t;
    signal axi_out : axi4_m2s_t;
    signal axi_in  : axi4_s2m_t := AXI4_S2M_INIT;

    constant CLK_PERIOD : time := 10 ns;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    -- Helper: complete a single-beat read on the AXI slave side
    -- Waits for arvalid, accepts, sends rdata, waits for DUT to consume.
    procedure axi_slave_read(
        signal ai : out axi4_s2m_t;
        signal ao : in  axi4_m2s_t;
        rdata     : in  std_logic_vector(127 downto 0)
    ) is
    begin
        wait until rising_edge(clk) and ao.arvalid = '1';
        ai.arready <= '1';
        wait until rising_edge(clk);
        ai.arready <= '0';
        -- DUT now in RD_x_RESP with rready='1'
        wait until rising_edge(clk) and ao.rready = '1';
        ai.rvalid <= '1';
        ai.rdata  <= rdata;
        ai.rlast  <= '1';
        -- Wait until DUT consumes (drops rready)
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        ai.rvalid <= '0';
        ai.rlast  <= '0';
    end procedure;

    -- Helper: complete a single-beat write on the AXI slave side
    -- DUT fires wvalid for 1 cycle only, so keep wready='1' preemptively.
    procedure axi_slave_write(
        signal ai : out axi4_s2m_t;
        signal ao : in  axi4_m2s_t
    ) is
    begin
        wait until rising_edge(clk) and ao.awvalid = '1';
        ai.awready <= '1';
        wait until rising_edge(clk);
        ai.awready <= '0';
        -- Keep wready asserted so we catch the 1-cycle wvalid pulse
        ai.wready <= '1';
        wait until rising_edge(clk) and ao.wvalid = '1';
        wait until rising_edge(clk);
        ai.wready <= '0';
        -- DUT is in ST_WR_RESP with bready='1', send B
        ai.bvalid <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        ai.bvalid <= '0';
    end procedure;

begin

    clk <= not clk after CLK_PERIOD / 2;

    u_dut : entity work.gpu_dma_arb_lite
        port map (
            clk       => clk,
            rst       => rst,
            rd_a_req  => rd_a_req,
            rd_a_resp => rd_a_resp,
            rd_b_req  => rd_b_req,
            rd_b_resp => rd_b_resp,
            wr_req    => wr_req,
            wr_data   => wr_data,
            wr_resp   => wr_resp,
            axi_out   => axi_out,
            axi_in    => axi_in
        );

    stim : process
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Single-beat read on port A
        ---------------------------------------------------------------
        report "Test 1: Single-beat read port A";
        rd_a_req.valid <= '1';
        rd_a_req.addr  <= x"0000000000001000";
        rd_a_req.len   <= std_logic_vector(to_unsigned(1, 9));
        wait until rising_edge(clk) and rd_a_resp.ready = '1';
        rd_a_req.valid <= '0';

        -- AXI slave side
        wait until rising_edge(clk) and axi_out.arvalid = '1';
        check(axi_out.araddr = x"0000000000001000", "AR addr correct");
        check(axi_out.arlen = x"00", "AR len=0 (1 beat)");
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= x"DEADBEEF_12345678_AABBCCDD_11223344";
        axi_in.rlast  <= '1';

        wait until rising_edge(clk) and rd_a_resp.data_valid = '1';
        check(rd_a_resp.data = x"DEADBEEF_12345678_AABBCCDD_11223344", "rd_a data match");
        check(rd_a_resp.data_last = '1', "rd_a data_last");
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 2: Single-beat read on port B
        ---------------------------------------------------------------
        report "Test 2: Single-beat read port B";
        rd_b_req.valid <= '1';
        rd_b_req.addr  <= x"0000000000002000";
        rd_b_req.len   <= std_logic_vector(to_unsigned(1, 9));
        wait until rising_edge(clk) and rd_b_resp.ready = '1';
        rd_b_req.valid <= '0';

        wait until rising_edge(clk) and axi_out.arvalid = '1';
        check(axi_out.araddr = x"0000000000002000", "AR addr port B");
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= x"CAFEBABE_DEADCAFE_00112233_44556677";
        axi_in.rlast  <= '1';

        wait until rising_edge(clk) and rd_b_resp.data_valid = '1';
        check(rd_b_resp.data = x"CAFEBABE_DEADCAFE_00112233_44556677", "rd_b data match");
        check(rd_b_resp.data_last = '1', "rd_b data_last");
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: Single-beat write
        ---------------------------------------------------------------
        report "Test 3: Single-beat write";
        wr_req.valid <= '1';
        wr_req.addr  <= x"0000000000003000";
        wr_req.len   <= std_logic_vector(to_unsigned(1, 9));
        wait until rising_edge(clk) and wr_resp.req_ready = '1';
        wr_req.valid <= '0';

        -- AW phase
        wait until rising_edge(clk) and axi_out.awvalid = '1';
        check(axi_out.awaddr = x"0000000000003000", "AW addr correct");
        axi_in.awready <= '1';
        wait until rising_edge(clk);
        axi_in.awready <= '0';

        -- DUT now in ST_WR_DATA. Provide write data.
        -- Pre-assert wready so AXI slave catches the 1-cycle wvalid pulse.
        axi_in.wready <= '1';
        wait until rising_edge(clk);
        wr_data.valid <= '1';
        wr_data.data  <= x"FFEEDDCC_BBAA9988_77665544_33221100";
        wr_data.strb  <= x"FFFF";
        wr_data.last  <= '1';

        -- DUT accepts data on next edge, fires wvalid for 1 cycle
        wait until rising_edge(clk) and wr_resp.data_ready = '1';
        wr_data.valid <= '0';
        wr_data.last  <= '0';
        -- wvalid and data_ready are co-asserted; check W channel now
        check(axi_out.wvalid = '1', "W valid");
        check(axi_out.wdata = x"FFEEDDCC_BBAA9988_77665544_33221100", "W data match");
        check(axi_out.wlast = '1', "W last");

        wait until rising_edge(clk);
        axi_in.wready <= '0';

        -- DUT in ST_WR_RESP with bready='1', send B
        axi_in.bvalid <= '1';
        wait until rising_edge(clk) and wr_resp.bresp_valid = '1';
        axi_in.bvalid <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 4: Priority — simultaneous A+B, A wins
        ---------------------------------------------------------------
        report "Test 4: Priority A > B";
        rd_a_req.valid <= '1';
        rd_a_req.addr  <= x"000000000000A000";
        rd_a_req.len   <= std_logic_vector(to_unsigned(1, 9));
        rd_b_req.valid <= '1';
        rd_b_req.addr  <= x"000000000000B000";
        rd_b_req.len   <= std_logic_vector(to_unsigned(1, 9));

        -- A should get ready first
        wait until rising_edge(clk) and rd_a_resp.ready = '1';
        rd_a_req.valid <= '0';

        -- Complete A's AXI read
        wait until rising_edge(clk) and axi_out.arvalid = '1';
        check(axi_out.araddr = x"000000000000A000", "AR addr = A's address");
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= x"AAAA0000_AAAA0000_AAAA0000_AAAA0000";
        axi_in.rlast  <= '1';
        wait until rising_edge(clk) and rd_a_resp.data_valid = '1';
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';

        -- Now B should get serviced (still pending)
        wait until rising_edge(clk) and rd_b_resp.ready = '1';
        rd_b_req.valid <= '0';

        wait until rising_edge(clk) and axi_out.arvalid = '1';
        check(axi_out.araddr = x"000000000000B000", "AR addr = B's address");
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= x"BBBB0000_BBBB0000_BBBB0000_BBBB0000";
        axi_in.rlast  <= '1';
        wait until rising_edge(clk) and rd_b_resp.data_valid = '1';
        check(rd_b_resp.data = x"BBBB0000_BBBB0000_BBBB0000_BBBB0000", "B data match");
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 5: Priority B > write (simultaneous B read + write)
        ---------------------------------------------------------------
        report "Test 5: Priority B > write";
        rd_b_req.valid <= '1';
        rd_b_req.addr  <= x"0000000000005000";
        rd_b_req.len   <= std_logic_vector(to_unsigned(1, 9));
        wr_req.valid   <= '1';
        wr_req.addr    <= x"0000000000006000";
        wr_req.len     <= std_logic_vector(to_unsigned(1, 9));

        -- B should win over write
        wait until rising_edge(clk) and rd_b_resp.ready = '1';
        rd_b_req.valid <= '0';

        -- Complete B's AXI read
        wait until rising_edge(clk) and axi_out.arvalid = '1';
        check(axi_out.araddr = x"0000000000005000", "AR addr = B's address");
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= x"55550000_55550000_55550000_55550000";
        axi_in.rlast  <= '1';
        wait until rising_edge(clk) and rd_b_resp.data_valid = '1';
        check(rd_b_resp.data = x"55550000_55550000_55550000_55550000", "B data match");
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';

        -- Now write should get serviced
        wait until rising_edge(clk) and wr_resp.req_ready = '1';
        wr_req.valid <= '0';

        wait until rising_edge(clk) and axi_out.awvalid = '1';
        check(axi_out.awaddr = x"0000000000006000", "AW addr = write's address");
        axi_in.awready <= '1';
        wait until rising_edge(clk);
        axi_in.awready <= '0';

        axi_in.wready <= '1';
        wait until rising_edge(clk);
        wr_data.valid <= '1';
        wr_data.data  <= x"66660000_66660000_66660000_66660000";
        wr_data.strb  <= x"FFFF";
        wr_data.last  <= '1';
        wait until rising_edge(clk) and wr_resp.data_ready = '1';
        wr_data.valid <= '0';
        wr_data.last  <= '0';
        wait until rising_edge(clk);
        axi_in.wready <= '0';

        axi_in.bvalid <= '1';
        wait until rising_edge(clk) and wr_resp.bresp_valid = '1';
        axi_in.bvalid <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 6: Priority — simultaneous read A + write, read wins
        ---------------------------------------------------------------
        report "Test 6: Priority read A > write";
        rd_a_req.valid <= '1';
        rd_a_req.addr  <= x"000000000000C000";
        rd_a_req.len   <= std_logic_vector(to_unsigned(1, 9));
        wr_req.valid   <= '1';
        wr_req.addr    <= x"000000000000D000";
        wr_req.len     <= std_logic_vector(to_unsigned(1, 9));

        -- Read A should win
        wait until rising_edge(clk) and rd_a_resp.ready = '1';
        rd_a_req.valid <= '0';

        -- Complete read A via AXI
        wait until rising_edge(clk) and axi_out.arvalid = '1';
        axi_in.arready <= '1';
        wait until rising_edge(clk);
        axi_in.arready <= '0';

        wait until rising_edge(clk) and axi_out.rready = '1';
        axi_in.rvalid <= '1';
        axi_in.rdata  <= (others => '0');
        axi_in.rlast  <= '1';
        wait until rising_edge(clk) and rd_a_resp.data_valid = '1';
        axi_in.rvalid <= '0';
        axi_in.rlast  <= '0';

        -- Now write should get serviced
        wait until rising_edge(clk) and wr_resp.req_ready = '1';
        wr_req.valid <= '0';

        wait until rising_edge(clk) and axi_out.awvalid = '1';
        check(axi_out.awaddr = x"000000000000D000", "AW addr = write's address");
        axi_in.awready <= '1';
        wait until rising_edge(clk);
        axi_in.awready <= '0';

        -- Pre-assert wready, provide data
        axi_in.wready <= '1';
        wait until rising_edge(clk);
        wr_data.valid <= '1';
        wr_data.data  <= (others => '1');
        wr_data.strb  <= x"FFFF";
        wr_data.last  <= '1';

        wait until rising_edge(clk) and wr_resp.data_ready = '1';
        wr_data.valid <= '0';
        wr_data.last  <= '0';
        wait until rising_edge(clk);
        axi_in.wready <= '0';

        axi_in.bvalid <= '1';
        wait until rising_edge(clk) and wr_resp.bresp_valid = '1';
        axi_in.bvalid <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        report "=== ALL GPU DMA ARB LITE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
