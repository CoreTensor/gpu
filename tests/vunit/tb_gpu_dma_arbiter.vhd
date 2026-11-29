-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_gpu_dma_arbiter.vhd
-- Standard: VHDL-2008
-- Testbench for GPU DMA arbiter

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi_dma_pkg.all;
use work.axi4_pkg.all;

entity tb_gpu_dma_arbiter is
end entity tb_gpu_dma_arbiter;

architecture sim of tb_gpu_dma_arbiter is

    constant NUM_RD : positive := 3;
    constant NUM_WR : positive := 2;

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';

    signal rd_req    : dma_rd_req_array_t(0 to NUM_RD - 1) :=
        (others => DMA_RD_REQ_INIT);
    signal rd_resp   : dma_rd_resp_array_t(0 to NUM_RD - 1);

    signal wr_req    : dma_wr_req_array_t(0 to NUM_WR - 1) :=
        (others => DMA_WR_REQ_INIT);
    signal wr_data   : dma_wr_data_array_t(0 to NUM_WR - 1) :=
        (others => DMA_WR_DATA_INIT);
    signal wr_resp   : dma_wr_resp_array_t(0 to NUM_WR - 1);

    signal m_axi_out : axi4_m2s_t;
    signal m_axi_in  : axi4_s2m_t := AXI4_S2M_INIT;

    signal axi_error : std_logic;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    -- Watchdog: kill simulation if it runs too long
    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.dma_arbiter
        generic map (
            G_NUM_RD_CH   => NUM_RD,
            G_NUM_WR_CH   => NUM_WR,
            G_ROUND_ROBIN => true
        )
        port map (
            clk       => clk,
            rst       => rst,
            rd_req    => rd_req,
            rd_resp   => rd_resp,
            wr_req    => wr_req,
            wr_data   => wr_data,
            wr_resp   => wr_resp,
            m_axi_out => m_axi_out,
            m_axi_in  => m_axi_in,
            axi_error => axi_error
        );

    -- AXI slave responder: instant accept for reads (1-beat, data=addr[31:0])
    -- and writes (1-beat, OK response)
    axi_resp : process(clk)
    begin
        if rising_edge(clk) then
            -- AR channel
            m_axi_in.arready <= '1';

            -- R channel: respond 1 cycle after arvalid
            if m_axi_out.arvalid = '1' and m_axi_in.arready = '1' then
                m_axi_in.rvalid <= '1';
                m_axi_in.rdata  <= x"00000000" &
                                   x"00000000" &
                                   m_axi_out.araddr(63 downto 32) &
                                   m_axi_out.araddr(31 downto 0);
                m_axi_in.rlast  <= '1';
                m_axi_in.rresp  <= work.axi4_pkg.AXI_RESP_OKAY;
            elsif m_axi_in.rvalid = '1' and m_axi_out.rready = '1' then
                m_axi_in.rvalid <= '0';
            end if;

            -- AW channel
            m_axi_in.awready <= '1';

            -- W channel
            m_axi_in.wready <= '1';

            -- B channel: respond after wlast
            if m_axi_out.wvalid = '1' and m_axi_out.wlast = '1' and
               m_axi_in.wready = '1' then
                m_axi_in.bvalid <= '1';
                m_axi_in.bresp  <= work.axi4_pkg.AXI_RESP_OKAY;
            elsif m_axi_in.bvalid = '1' and m_axi_out.bready = '1' then
                m_axi_in.bvalid <= '0';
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
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Idle state
        -----------------------------------------------------------------
        report "Test: Idle state";
        check(m_axi_out.arvalid = '0', "AR idle");
        check(m_axi_out.awvalid = '0', "AW idle");
        check(axi_error = '0', "No error");

        -----------------------------------------------------------------
        -- Test: Single read channel 0
        -----------------------------------------------------------------
        report "Test: Single read ch0";
        rd_req(0).valid <= '1';
        rd_req(0).addr  <= x"00000000_DEAD0000";
        rd_req(0).len   <= std_logic_vector(to_unsigned(1, 9));
        wait until rising_edge(clk) and rd_resp(0).ready = '1';
        rd_req(0).valid <= '0';

        -- Wait for data
        wait until rising_edge(clk) and rd_resp(0).data_valid = '1';
        check(rd_resp(0).data(31 downto 0) = x"DEAD0000",
              "Read ch0 data lo");
        check(rd_resp(0).data_last = '1', "Read ch0 last");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Single write channel 0
        -----------------------------------------------------------------
        report "Test: Single write ch0";
        wr_req(0).valid <= '1';
        wr_req(0).addr  <= x"00000000_BEEF0000";
        wr_req(0).len   <= std_logic_vector(to_unsigned(1, 9));
        wait until rising_edge(clk) and wr_resp(0).req_ready = '1';
        wr_req(0).valid <= '0';

        -- Provide write data
        wait until rising_edge(clk) and wr_resp(0).data_ready = '1';
        wr_data(0).valid <= '1';
        wr_data(0).data  <= x"CAFEBABE" & x"12345678" & x"00000000" & x"00000000";
        wr_data(0).strb  <= (others => '1');
        wr_data(0).last  <= '1';
        wait until rising_edge(clk);
        wr_data(0).valid <= '0';
        wr_data(0).last  <= '0';

        -- Wait for bresp
        wait until rising_edge(clk) and wr_resp(0).bresp_valid = '1';
        check(wr_resp(0).bresp_error = '0', "Write ch0 no error");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: Round-robin (two reads pending)
        -----------------------------------------------------------------
        report "Test: Round-robin";
        -- Submit read on ch1 and ch2 simultaneously
        rd_req(1).valid <= '1';
        rd_req(1).addr  <= x"00000000_11110000";
        rd_req(1).len   <= std_logic_vector(to_unsigned(1, 9));
        rd_req(2).valid <= '1';
        rd_req(2).addr  <= x"00000000_22220000";
        rd_req(2).len   <= std_logic_vector(to_unsigned(1, 9));

        -- First grant
        wait until rising_edge(clk) and
            (rd_resp(1).ready = '1' or rd_resp(2).ready = '1');
        -- One should be granted first
        if rd_resp(1).ready = '1' then
            rd_req(1).valid <= '0';
            wait until rising_edge(clk) and rd_resp(1).data_valid = '1';
            check(rd_resp(1).data(31 downto 0) = x"11110000",
                  "RR: ch1 served first");
        else
            rd_req(2).valid <= '0';
            wait until rising_edge(clk) and rd_resp(2).data_valid = '1';
            check(rd_resp(2).data(31 downto 0) = x"22220000",
                  "RR: ch2 served first");
        end if;

        wait_cycles(2);

        -- Second should be served
        wait until rising_edge(clk) and
            (rd_resp(1).ready = '1' or rd_resp(2).ready = '1');
        if rd_req(1).valid = '1' then
            rd_req(1).valid <= '0';
            wait until rising_edge(clk) and rd_resp(1).data_valid = '1';
            check(rd_resp(1).data_last = '1', "RR: ch1 served second");
        else
            rd_req(2).valid <= '0';
            wait until rising_edge(clk) and rd_resp(2).data_valid = '1';
            check(rd_resp(2).data_last = '1', "RR: ch2 served second");
        end if;

        wait_cycles(3);

        -----------------------------------------------------------------
        -- Test: Error not latched on clean txn
        -----------------------------------------------------------------
        report "Test: No error after clean transactions";
        check(axi_error = '0', "No AXI error");

        -----------------------------------------------------------------
        report "=== ALL GPU DMA ARBITER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
