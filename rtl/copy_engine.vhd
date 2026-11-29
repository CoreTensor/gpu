-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- copy_engine.vhd
-- Standard: VHDL-2008
-- Copy engine: COPY (1D memcpy), COPY_2D (pitched rows), FILL (pattern32).
-- Multi-beat DMA bursts with 4KB page-boundary splitting.
-- Uses burst_page_limit(), compute_wstrb(), bytes_to_beats() from axi_dma_pkg.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity copy_engine is
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;

        -- Command input
        cmd_valid      : in  std_logic;
        cmd_header     : in  cmd_header_t;
        cmd_data       : in  std_logic_vector(255 downto 0);
        cmd_ready      : out std_logic;

        -- DMA read
        dma_rd_req     : out dma_rd_req_t;
        dma_rd_resp    : in  dma_rd_resp_t;

        -- DMA read data backpressure (to arbiter rd_data_ready)
        dma_rd_data_rdy : out std_logic;

        -- DMA write
        dma_wr_req     : out dma_wr_req_t;
        dma_wr_data    : out dma_wr_data_t;
        dma_wr_resp    : in  dma_wr_resp_t;

        -- Fault output (to fault aggregation)
        fault_valid    : out std_logic;
        fault_entry    : out fault_entry_t
    );
end entity copy_engine;

architecture rtl of copy_engine is

    type ce_state_t is (
        CE_IDLE,
        CE_BURST_CALC,    -- Calculate burst length
        CE_RD_WR_REQ,     -- Issue read + write requests (COPY/COPY_2D)
        CE_WR_REQ_ONLY,   -- Issue write request only (FILL)
        CE_BURST_COPY,    -- Stream read data → write data
        CE_BURST_FILL,    -- Stream pattern data
        CE_WR_RESP,       -- Wait for write response
        CE_BURST_UPDATE,  -- Update pointers, check done
        CE_ROW_NEXT,      -- COPY_2D: advance to next row
        CE_ERROR          -- DMA error — report fault, return to idle
    );

    signal state : ce_state_t := CE_IDLE;

    -- Operation mode
    signal is_fill   : std_logic := '0';
    signal is_2d     : std_logic := '0';

    -- Current transfer state
    signal src_addr   : unsigned(63 downto 0) := (others => '0');
    signal dst_addr   : unsigned(63 downto 0) := (others => '0');
    signal remaining  : unsigned(31 downto 0) := (others => '0');

    -- COPY_2D state
    signal row_base_src : unsigned(63 downto 0) := (others => '0');
    signal row_base_dst : unsigned(63 downto 0) := (others => '0');
    signal row_bytes    : unsigned(15 downto 0) := (others => '0');
    signal row_remain   : unsigned(15 downto 0) := (others => '0');
    signal rows_left    : unsigned(15 downto 0) := (others => '0');
    signal src_pitch    : unsigned(15 downto 0) := (others => '0');
    signal dst_pitch    : unsigned(15 downto 0) := (others => '0');

    -- FILL pattern
    signal pattern32 : std_logic_vector(31 downto 0) := (others => '0');

    -- Burst state
    constant MAX_BURST : positive := 256;
    constant PAGE_4KB  : unsigned(63 downto 0) := to_unsigned(4096, 64); -- matches GPU_PAGE_SIZE
    signal burst_beats      : unsigned(8 downto 0) := (others => '0');
    signal beat_cnt         : unsigned(8 downto 0) := (others => '0');
    signal rd_accepted      : std_logic := '0';
    signal wr_accepted      : std_logic := '0';
    signal burst_bytes_total: unsigned(31 downto 0) := (others => '0');

    -- Is this the final burst of the current transfer?
    signal is_final_burst   : std_logic := '0';

    -- Read data backpressure: accept read beat only when write data consumed
    signal rd_data_rdy_r    : std_logic := '0';

    -- Fault output registers
    signal fault_valid_r : std_logic := '0';
    signal fault_addr_r  : unsigned(63 downto 0) := (others => '0');
    signal fault_is_write: std_logic := '0';

    -- Fault entry — individual signals (GHDL synthesis workaround)
    signal fe_reason : std_logic_vector(31 downto 0) := (others => '0');
    signal fe_engine : std_logic_vector(15 downto 0) := (others => '0');
    signal fe_vmid   : std_logic_vector(15 downto 0) := (others => '0');
    signal fe_va     : std_logic_vector(63 downto 0) := (others => '0');
    signal fe_info   : std_logic_vector(63 downto 0) := (others => '0');

    -- Output registers
    signal cmd_ready_r : std_logic := '0';

    -- DMA read request — individual signals (GHDL synthesis workaround)
    signal rr_valid : std_logic := '0';
    signal rr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal rr_len   : std_logic_vector(8 downto 0) := (others => '0');

    -- DMA write request — individual signals (GHDL synthesis workaround)
    signal wr_valid : std_logic := '0';
    signal wr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wr_len   : std_logic_vector(8 downto 0) := (others => '0');

    -- DMA write data — individual signals (GHDL synthesis workaround)
    signal wdv     : std_logic := '0';
    signal wddata  : std_logic_vector(127 downto 0) := (others => '0');
    signal wdstrb  : std_logic_vector(15 downto 0) := (others => '0');
    signal wdlast  : std_logic := '0';

begin

    cmd_ready       <= cmd_ready_r;
    dma_rd_data_rdy <= rd_data_rdy_r;
    fault_valid     <= fault_valid_r;

    -- Record aggregation (GHDL workaround)
    dma_rd_req  <= (valid => rr_valid, addr => rr_addr, len => rr_len);
    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wdv, data => wddata, strb => wdstrb, last => wdlast);
    fault_entry <= (reason => fe_reason, engine => fe_engine,
                    vmid => fe_vmid, va => fe_va, info => fe_info);

    process(clk)
        variable total_beats_v : unsigned(8 downto 0);
        variable burst_v       : unsigned(8 downto 0);
        variable active_bytes  : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= CE_IDLE;
                cmd_ready_r <= '0';
                is_fill     <= '0';
                is_2d       <= '0';
                rr_valid    <= '0';
                rr_addr     <= (others => '0');
                rr_len      <= (others => '0');
                wr_valid    <= '0';
                wr_addr     <= (others => '0');
                wr_len      <= (others => '0');
                wdv         <= '0';
                wddata      <= (others => '0');
                wdstrb      <= (others => '0');
                wdlast      <= '0';
                fault_valid_r <= '0';
                fe_reason   <= (others => '0');
                fe_engine   <= (others => '0');
                fe_vmid     <= (others => '0');
                fe_va       <= (others => '0');
                fe_info     <= (others => '0');
                fault_addr_r  <= (others => '0');
                fault_is_write <= '0';
                rd_data_rdy_r <= '0';
                src_addr    <= (others => '0');
                dst_addr    <= (others => '0');
                remaining   <= (others => '0');
                row_base_src<= (others => '0');
                row_base_dst<= (others => '0');
                row_bytes   <= (others => '0');
                row_remain  <= (others => '0');
                rows_left   <= (others => '0');
                src_pitch   <= (others => '0');
                dst_pitch   <= (others => '0');
                pattern32   <= (others => '0');
                burst_beats <= (others => '0');
                beat_cnt    <= (others => '0');
                rd_accepted <= '0';
                wr_accepted <= '0';
                burst_bytes_total <= (others => '0');
                is_final_burst <= '0';
            else

                case state is
                    -----------------------------------------------------------
                    when CE_IDLE =>
                        cmd_ready_r   <= '0';
                        rr_valid      <= '0';
                        wr_valid      <= '0';
                        wdv           <= '0';
                        fault_valid_r <= '0';
                        rd_data_rdy_r <= '0';

                        if cmd_valid = '1' and cmd_ready_r = '0' then
                            if cmd_header.opcode = OPC_COPY then
                                is_fill   <= '0';
                                is_2d     <= '0';
                                src_addr  <= unsigned(cmd_data(63 downto 0));
                                dst_addr  <= unsigned(cmd_data(127 downto 64));
                                remaining <= unsigned(cmd_data(159 downto 128));
                                state <= CE_BURST_CALC;

                            elsif cmd_header.opcode = OPC_FILL then
                                is_fill   <= '1';
                                is_2d     <= '0';
                                dst_addr  <= unsigned(cmd_data(63 downto 0));
                                remaining <= unsigned(cmd_data(95 downto 64));
                                pattern32 <= cmd_data(127 downto 96);
                                state <= CE_BURST_CALC;

                            elsif cmd_header.opcode = OPC_COPY_2D then
                                is_fill     <= '0';
                                is_2d       <= '1';
                                src_addr    <= unsigned(cmd_data(63 downto 0));
                                dst_addr    <= unsigned(cmd_data(127 downto 64));
                                row_bytes   <= unsigned(cmd_data(143 downto 128));
                                rows_left   <= unsigned(cmd_data(159 downto 144));
                                src_pitch   <= unsigned(cmd_data(175 downto 160));
                                dst_pitch   <= unsigned(cmd_data(191 downto 176));
                                row_base_src <= unsigned(cmd_data(63 downto 0));
                                row_base_dst <= unsigned(cmd_data(127 downto 64));
                                remaining <= resize(
                                    unsigned(cmd_data(143 downto 128)), 32);
                                row_remain <= unsigned(cmd_data(143 downto 128));
                                state <= CE_BURST_CALC;

                            else
                                cmd_ready_r <= '1';
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Calculate burst length
                    -----------------------------------------------------------
                    when CE_BURST_CALC =>
                        -- Active byte count for this segment
                        if is_2d = '1' then
                            active_bytes := resize(row_remain, 32);
                        else
                            active_bytes := remaining;
                        end if;

                        -- Convert to beats
                        total_beats_v := resize(
                            bytes_to_beats(active_bytes), 9);

                        -- Limit by dst page boundary
                        burst_v := burst_page_limit(
                            dst_addr, total_beats_v,
                            resize(PAGE_4KB, dst_addr'length),
                            MAX_BURST);

                        -- For COPY/COPY_2D: also limit by src page boundary
                        if is_fill = '0' then
                            burst_v := burst_page_limit(
                                src_addr, burst_v,
                                resize(PAGE_4KB, src_addr'length),
                                MAX_BURST);
                        end if;

                        burst_beats <= burst_v;
                        beat_cnt    <= burst_v;

                        -- Compute total bytes this burst transfers
                        if resize(burst_v, 32) >= resize(total_beats_v, 32) then
                            burst_bytes_total <= active_bytes;
                            is_final_burst    <= '1';
                        else
                            burst_bytes_total <= resize(
                                burst_v * to_unsigned(AXI_BEAT_BYTES,
                                    burst_v'length), 32);
                            is_final_burst    <= '0';
                        end if;

                        rd_accepted <= '0';
                        wr_accepted <= '0';

                        if is_fill = '1' then
                            state <= CE_WR_REQ_ONLY;
                        else
                            state <= CE_RD_WR_REQ;
                        end if;

                    -----------------------------------------------------------
                    -- Issue read + write requests (COPY/COPY_2D)
                    -----------------------------------------------------------
                    when CE_RD_WR_REQ =>
                        if rd_accepted = '0' then
                            rr_valid <= '1';
                            rr_addr  <= std_logic_vector(src_addr);
                            rr_len   <= std_logic_vector(burst_beats);
                        end if;

                        if wr_accepted = '0' then
                            wr_valid <= '1';
                            wr_addr  <= std_logic_vector(dst_addr);
                            wr_len   <= std_logic_vector(burst_beats);
                        end if;

                        -- Track acceptance
                        if dma_rd_resp.ready = '1' and rd_accepted = '0' then
                            rd_accepted <= '1';
                            rr_valid    <= '0';
                        end if;
                        if dma_wr_resp.req_ready = '1' and wr_accepted = '0' then
                            wr_accepted <= '1';
                            wr_valid    <= '0';
                        end if;

                        -- Both accepted → start streaming
                        if (rd_accepted = '1' or dma_rd_resp.ready = '1') and
                           (wr_accepted = '1' or dma_wr_resp.req_ready = '1') then
                            rr_valid <= '0';
                            wr_valid <= '0';
                            -- Allow first read beat through
                            rd_data_rdy_r  <= '1';
                            state <= CE_BURST_COPY;
                        end if;

                    -----------------------------------------------------------
                    -- Issue write request only (FILL)
                    -----------------------------------------------------------
                    when CE_WR_REQ_ONLY =>
                        wr_valid <= '1';
                        wr_addr  <= std_logic_vector(dst_addr);
                        wr_len   <= std_logic_vector(burst_beats);

                        if dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= CE_BURST_FILL;
                        end if;

                    -----------------------------------------------------------
                    -- Stream: read data → write data (COPY/COPY_2D)
                    -----------------------------------------------------------
                    when CE_BURST_COPY =>
                        -- Accept read data only when write side is free
                        if wdv = '0' then
                            rd_data_rdy_r <= '1';
                        else
                            rd_data_rdy_r <= '0';
                        end if;

                        -- Capture read beat → write beat
                        if dma_rd_resp.data_valid = '1' and
                           rd_data_rdy_r = '1' then
                            -- Deassert immediately: buffer now occupied
                            rd_data_rdy_r <= '0';
                            if dma_rd_resp.rresp_error = '1' then
                                fault_addr_r   <= src_addr;
                                fault_is_write <= '0';
                                state <= CE_ERROR;
                            else
                                wdv    <= '1';
                                wddata <= dma_rd_resp.data;
                                if beat_cnt <= 1 then
                                    wdlast <= '1';
                                    if is_final_burst = '1' then
                                        if is_2d = '1' then
                                            wdstrb <= compute_wstrb(
                                                resize(row_remain, 16));
                                        else
                                            wdstrb <= compute_wstrb(
                                                resize(remaining, 16));
                                        end if;
                                    else
                                        wdstrb <= (others => '1');
                                    end if;
                                else
                                    wdlast <= '0';
                                    wdstrb <= (others => '1');
                                end if;
                            end if;
                        end if;

                        -- Write data accepted
                        if wdv = '1' and
                           dma_wr_resp.data_ready = '1' then
                            beat_cnt <= beat_cnt - 1;
                            wdv <= '0';
                            if beat_cnt <= 1 then
                                rd_data_rdy_r <= '0';
                                state <= CE_WR_RESP;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Stream pattern data (FILL)
                    -----------------------------------------------------------
                    when CE_BURST_FILL =>
                        wdv    <= '1';
                        wddata <= pattern32 & pattern32 &
                                  pattern32 & pattern32;
                        if beat_cnt <= 1 then
                            wdlast <= '1';
                            if is_final_burst = '1' then
                                wdstrb <= compute_wstrb(
                                    resize(remaining, 16));
                            else
                                wdstrb <= (others => '1');
                            end if;
                        else
                            wdlast <= '0';
                            wdstrb <= (others => '1');
                        end if;

                        -- Transfer when both valid and ready (AXI handshake)
                        if wdv = '1' and
                           dma_wr_resp.data_ready = '1' then
                            beat_cnt <= beat_cnt - 1;
                            if beat_cnt <= 1 then
                                wdv   <= '0';
                                state <= CE_WR_RESP;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Wait for write response
                    -----------------------------------------------------------
                    when CE_WR_RESP =>
                        wdv <= '0';
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                fault_addr_r   <= dst_addr;
                                fault_is_write <= '1';
                                state <= CE_ERROR;
                            else
                                state <= CE_BURST_UPDATE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Update pointers by burst amount
                    -----------------------------------------------------------
                    when CE_BURST_UPDATE =>
                        src_addr  <= src_addr  + resize(burst_bytes_total, 64);
                        dst_addr  <= dst_addr  + resize(burst_bytes_total, 64);
                        remaining <= remaining - burst_bytes_total;

                        if is_2d = '1' then
                            row_remain <= row_remain -
                                resize(burst_bytes_total, 16);

                            if burst_bytes_total >= resize(row_remain, 32) then
                                state <= CE_ROW_NEXT;
                            elsif remaining <= burst_bytes_total then
                                cmd_ready_r <= '1';
                                state <= CE_IDLE;
                            else
                                state <= CE_BURST_CALC;
                            end if;
                        else
                            if remaining <= burst_bytes_total then
                                cmd_ready_r <= '1';
                                state <= CE_IDLE;
                            else
                                state <= CE_BURST_CALC;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- COPY_2D: advance to next row
                    -----------------------------------------------------------
                    when CE_ROW_NEXT =>
                        rows_left <= rows_left - 1;
                        if rows_left <= 1 then
                            cmd_ready_r <= '1';
                            state <= CE_IDLE;
                        else
                            row_base_src <= row_base_src +
                                resize(src_pitch, 64);
                            row_base_dst <= row_base_dst +
                                resize(dst_pitch, 64);
                            src_addr <= row_base_src +
                                resize(src_pitch, 64);
                            dst_addr <= row_base_dst +
                                resize(dst_pitch, 64);
                            row_remain <= row_bytes;
                            remaining  <= resize(row_bytes, 32);
                            state <= CE_BURST_CALC;
                        end if;

                    -----------------------------------------------------------
                    -- DMA error: report fault, return to idle
                    -----------------------------------------------------------
                    when CE_ERROR =>
                        fault_valid_r <= '1';
                        if fault_is_write = '1' then
                            fe_reason <= FAULT_DMA_WRITE_ERROR;
                        else
                            fe_reason <= FAULT_DMA_READ_ERROR;
                        end if;
                        fe_engine     <= x"00" & ENGINE_COPY;
                        fe_vmid       <= (others => '0');
                        fe_va         <= std_logic_vector(fault_addr_r);
                        fe_info       <= (others => '0');
                        rr_valid      <= '0';
                        wr_valid      <= '0';
                        wdv           <= '0';
                        rd_data_rdy_r <= '0';
                        cmd_ready_r   <= '1';
                        state         <= CE_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
