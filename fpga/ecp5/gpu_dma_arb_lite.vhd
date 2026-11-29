-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_dma_arb_lite.vhd
-- Standard: VHDL-2008
-- Minimal DMA arbiter for GPU megatest: 2 read requestors + 1 write requestor
-- to a single AXI4 BRAM slave (via eth_bram_axi_slave).
--
-- Read priority: port A (compute_frontend kernel header fetch) > port B (sm_cluster ifetch/LSU)
-- Write: only port B (sm_cluster LSU stores)
--
-- Single-beat transactions only (len=1). Serializes requests.
--
-- GHDL synthesis workaround: ALL record outputs use individual signals
-- with concurrent aggregation outside the process.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi_dma_pkg.all;

entity gpu_dma_arb_lite is
    port (
        clk      : in  std_logic;
        rst      : in  std_logic;

        -- Read port A (compute_frontend)
        rd_a_req  : in  dma_rd_req_t;
        rd_a_resp : out dma_rd_resp_t;

        -- Read port B (sm_cluster)
        rd_b_req  : in  dma_rd_req_t;
        rd_b_resp : out dma_rd_resp_t;

        -- Write port (sm_cluster)
        wr_req    : in  dma_wr_req_t;
        wr_data   : in  dma_wr_data_t;
        wr_resp   : out dma_wr_resp_t;

        -- AXI4 master to BRAM
        axi_out  : out axi4_m2s_t;
        axi_in   : in  axi4_s2m_t
    );
end entity gpu_dma_arb_lite;

architecture rtl of gpu_dma_arb_lite is

    type arb_state_t is (
        ST_IDLE,
        ST_RD_A_REQ,
        ST_RD_A_RESP,
        ST_RD_B_REQ,
        ST_RD_B_RESP,
        ST_WR_ADDR,
        ST_WR_DATA,
        ST_WR_RESP
    );
    signal state : arb_state_t := ST_IDLE;

    -- Registered AXI outputs (individual signals, GHDL workaround)
    signal mo_arvalid : std_logic := '0';
    signal mo_araddr  : std_logic_vector(63 downto 0) := (others => '0');
    signal mo_arlen   : std_logic_vector(7 downto 0) := (others => '0');
    signal mo_awvalid : std_logic := '0';
    signal mo_awaddr  : std_logic_vector(63 downto 0) := (others => '0');
    signal mo_awlen   : std_logic_vector(7 downto 0) := (others => '0');
    signal mo_wvalid  : std_logic := '0';
    signal mo_wdata   : std_logic_vector(127 downto 0) := (others => '0');
    signal mo_wstrb   : std_logic_vector(15 downto 0) := (others => '0');
    signal mo_wlast   : std_logic := '0';
    signal mo_rready  : std_logic := '0';
    signal mo_bready  : std_logic := '0';

    -- DMA read A response (individual signals, GHDL workaround)
    signal ra_ready      : std_logic := '0';
    signal ra_data_valid : std_logic := '0';
    signal ra_data       : std_logic_vector(127 downto 0) := (others => '0');
    signal ra_data_last  : std_logic := '0';
    signal ra_rresp_error: std_logic := '0';

    -- DMA read B response (individual signals, GHDL workaround)
    signal rb_ready      : std_logic := '0';
    signal rb_data_valid : std_logic := '0';
    signal rb_data       : std_logic_vector(127 downto 0) := (others => '0');
    signal rb_data_last  : std_logic := '0';
    signal rb_rresp_error: std_logic := '0';

    -- DMA write response (individual signals, GHDL workaround)
    signal w_req_ready   : std_logic := '0';
    signal w_data_ready  : std_logic := '0';
    signal w_bresp_valid : std_logic := '0';
    signal w_bresp_error : std_logic := '0';

    -- Latched burst counter for multi-beat
    signal beats_left : unsigned(8 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- Concurrent record aggregation (GHDL workaround: never drive records
    -- from the same process that drives plain std_logic/std_logic_vector)
    ---------------------------------------------------------------------------

    -- AXI output
    axi_out.arvalid <= mo_arvalid;
    axi_out.araddr  <= mo_araddr;
    axi_out.arlen   <= mo_arlen;
    axi_out.arsize  <= "100";  -- 16 bytes
    axi_out.arburst <= "01";   -- INCR
    axi_out.arid    <= (others => '0');
    axi_out.awvalid <= mo_awvalid;
    axi_out.awaddr  <= mo_awaddr;
    axi_out.awlen   <= mo_awlen;
    axi_out.awsize  <= "100";
    axi_out.awburst <= "01";
    axi_out.awid    <= (others => '0');
    axi_out.wvalid  <= mo_wvalid;
    axi_out.wdata   <= mo_wdata;
    axi_out.wstrb   <= mo_wstrb;
    axi_out.wlast   <= mo_wlast;
    axi_out.rready  <= mo_rready;
    axi_out.bready  <= mo_bready;

    -- Read A response
    rd_a_resp.ready       <= ra_ready;
    rd_a_resp.data_valid  <= ra_data_valid;
    rd_a_resp.data        <= ra_data;
    rd_a_resp.data_last   <= ra_data_last;
    rd_a_resp.data_ready  <= '0';
    rd_a_resp.rresp_error <= ra_rresp_error;

    -- Read B response
    rd_b_resp.ready       <= rb_ready;
    rd_b_resp.data_valid  <= rb_data_valid;
    rd_b_resp.data        <= rb_data;
    rd_b_resp.data_last   <= rb_data_last;
    rd_b_resp.data_ready  <= '0';
    rd_b_resp.rresp_error <= rb_rresp_error;

    -- Write response
    wr_resp.req_ready   <= w_req_ready;
    wr_resp.data_ready  <= w_data_ready;
    wr_resp.bresp_valid <= w_bresp_valid;
    wr_resp.bresp_error <= w_bresp_error;

    ---------------------------------------------------------------------------
    -- Main FSM (drives only individual signals, never records)
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= ST_IDLE;
                mo_arvalid   <= '0';
                mo_awvalid   <= '0';
                mo_wvalid    <= '0';
                mo_rready    <= '0';
                mo_bready    <= '0';
                ra_ready     <= '0';
                ra_data_valid<= '0';
                ra_data      <= (others => '0');
                ra_data_last <= '0';
                ra_rresp_error <= '0';
                rb_ready     <= '0';
                rb_data_valid<= '0';
                rb_data      <= (others => '0');
                rb_data_last <= '0';
                rb_rresp_error <= '0';
                w_req_ready  <= '0';
                w_data_ready <= '0';
                w_bresp_valid<= '0';
                w_bresp_error<= '0';
                beats_left   <= (others => '0');
            else
                -- Default: clear pulses
                ra_ready      <= '0';
                rb_ready      <= '0';
                ra_data_valid <= '0';
                rb_data_valid <= '0';
                w_req_ready   <= '0';
                w_data_ready  <= '0';
                w_bresp_valid <= '0';

                case state is
                    when ST_IDLE =>
                        mo_arvalid <= '0';
                        mo_awvalid <= '0';
                        mo_wvalid  <= '0';
                        mo_rready  <= '0';
                        mo_bready  <= '0';

                        -- Priority: read A > read B > write
                        if rd_a_req.valid = '1' then
                            ra_ready   <= '1';
                            mo_arvalid <= '1';
                            mo_araddr  <= rd_a_req.addr;
                            mo_arlen   <= std_logic_vector(
                                resize(unsigned(rd_a_req.len) - 1, 8));
                            beats_left <= unsigned(rd_a_req.len);
                            state      <= ST_RD_A_REQ;
                        elsif rd_b_req.valid = '1' then
                            rb_ready   <= '1';
                            mo_arvalid <= '1';
                            mo_araddr  <= rd_b_req.addr;
                            mo_arlen   <= std_logic_vector(
                                resize(unsigned(rd_b_req.len) - 1, 8));
                            beats_left <= unsigned(rd_b_req.len);
                            state      <= ST_RD_B_REQ;
                        elsif wr_req.valid = '1' then
                            w_req_ready <= '1';
                            mo_awvalid  <= '1';
                            mo_awaddr   <= wr_req.addr;
                            mo_awlen    <= std_logic_vector(
                                resize(unsigned(wr_req.len) - 1, 8));
                            state       <= ST_WR_ADDR;
                        end if;

                    -------------------------------------------------------
                    -- Read port A
                    -------------------------------------------------------
                    when ST_RD_A_REQ =>
                        if axi_in.arready = '1' then
                            mo_arvalid <= '0';
                            mo_rready  <= '1';
                            state      <= ST_RD_A_RESP;
                        end if;

                    when ST_RD_A_RESP =>
                        if axi_in.rvalid = '1' then
                            ra_data_valid  <= '1';
                            ra_data        <= axi_in.rdata;
                            ra_rresp_error <= '0';
                            beats_left <= beats_left - 1;
                            if axi_in.rlast = '1' or beats_left = 1 then
                                ra_data_last <= '1';
                                mo_rready    <= '0';
                                state        <= ST_IDLE;
                            else
                                ra_data_last <= '0';
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- Read port B
                    -------------------------------------------------------
                    when ST_RD_B_REQ =>
                        if axi_in.arready = '1' then
                            mo_arvalid <= '0';
                            mo_rready  <= '1';
                            state      <= ST_RD_B_RESP;
                        end if;

                    when ST_RD_B_RESP =>
                        if axi_in.rvalid = '1' then
                            rb_data_valid  <= '1';
                            rb_data        <= axi_in.rdata;
                            rb_rresp_error <= '0';
                            beats_left <= beats_left - 1;
                            if axi_in.rlast = '1' or beats_left = 1 then
                                rb_data_last <= '1';
                                mo_rready    <= '0';
                                state        <= ST_IDLE;
                            else
                                rb_data_last <= '0';
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- Write
                    -------------------------------------------------------
                    when ST_WR_ADDR =>
                        if axi_in.awready = '1' then
                            mo_awvalid <= '0';
                            state      <= ST_WR_DATA;
                        end if;

                    when ST_WR_DATA =>
                        if wr_data.valid = '1' then
                            w_data_ready <= '1';
                            mo_wvalid    <= '1';
                            mo_wdata     <= wr_data.data;
                            mo_wstrb     <= wr_data.strb;
                            mo_wlast     <= wr_data.last;
                            if wr_data.last = '1' then
                                mo_bready <= '1';
                                state     <= ST_WR_RESP;
                            end if;
                        end if;

                    when ST_WR_RESP =>
                        mo_wvalid <= '0';
                        if axi_in.bvalid = '1' then
                            w_bresp_valid <= '1';
                            w_bresp_error <= '0';
                            mo_bready     <= '0';
                            state         <= ST_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
