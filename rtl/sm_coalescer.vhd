-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_coalescer.vhd
-- Standard: VHDL-2008
-- Coalesces 16-lane memory addresses into burst DMA transactions.
-- Groups per-lane addresses by 16-byte cache line, issuing one DMA
-- transaction per unique cache line until all active lanes are serviced.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity sm_coalescer is
    generic (
        NUM_LANES : positive := 16
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Request from LSU
        req_valid    : in  std_logic;
        req_addrs    : in  std_logic_vector(NUM_LANES*64-1 downto 0);
        req_wdata    : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        req_exec     : in  std_logic_vector(NUM_LANES-1 downto 0);
        req_is_write : in  std_logic;
        req_ready    : out std_logic;

        -- Coalesced DMA read output
        coal_rd_req  : out dma_rd_req_t;
        coal_rd_resp : in  dma_rd_resp_t;
        coal_rd_data : out std_logic_vector(NUM_LANES*32-1 downto 0);

        -- Coalesced DMA write output
        coal_wr_req  : out dma_wr_req_t;
        coal_wr_data : out dma_wr_data_t;
        coal_wr_resp : in  dma_wr_resp_t;

        -- Completion
        done_valid   : out std_logic;
        done_fault   : out std_logic
    );
end entity sm_coalescer;

architecture rtl of sm_coalescer is

    type coal_state_t is (
        COAL_IDLE,
        COAL_FIND,
        COAL_READ_REQ,
        COAL_READ_DATA,
        COAL_WRITE_REQ,
        COAL_WRITE_DATA,
        COAL_WRITE_RESP,
        COAL_ADVANCE,
        COAL_DONE
    );

    signal state : coal_state_t := COAL_IDLE;

    -- Latched inputs
    signal lat_addrs    : std_logic_vector(NUM_LANES*64-1 downto 0) := (others => '0');
    signal lat_wdata    : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lat_exec     : std_logic_vector(NUM_LANES-1 downto 0)    := (others => '0');
    signal lat_is_write : std_logic := '0';

    -- Processing state
    signal pending_mask  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');
    signal cur_line      : std_logic_vector(63 downto 0) := (others => '0');
    signal lane_hit_mask : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

    -- Accumulated per-lane read results
    signal result_data : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');

    -- Output registers
    signal req_ready_r   : std_logic := '0';
    signal done_valid_r  : std_logic := '0';
    signal done_fault_r  : std_logic := '0';
    signal rd_req_r      : dma_rd_req_t  := DMA_RD_REQ_INIT;
    signal wr_req_r      : dma_wr_req_t  := DMA_WR_REQ_INIT;
    signal wr_data_r     : dma_wr_data_t := DMA_WR_DATA_INIT;

begin

    -- Concurrent output assignments
    req_ready    <= req_ready_r;
    done_valid   <= done_valid_r;
    done_fault   <= done_fault_r;
    coal_rd_req  <= rd_req_r;
    coal_rd_data <= result_data;
    coal_wr_req  <= wr_req_r;
    coal_wr_data <= wr_data_r;

    process(clk)
        variable first_lane : integer;
        variable lane_addr  : std_logic_vector(63 downto 0);
        variable lane_line  : std_logic_vector(63 downto 4);
        variable cur_tag    : std_logic_vector(63 downto 4);
        variable hit_mask_v : std_logic_vector(NUM_LANES-1 downto 0);
        variable check_addr : std_logic_vector(63 downto 0);
        variable byte_off   : natural;
        variable wr_beat    : std_logic_vector(127 downto 0);
        variable wr_strb    : std_logic_vector(15 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state         <= COAL_IDLE;
                req_ready_r   <= '0';
                done_valid_r  <= '0';
                done_fault_r  <= '0';
                rd_req_r      <= DMA_RD_REQ_INIT;
                wr_req_r      <= DMA_WR_REQ_INIT;
                wr_data_r     <= DMA_WR_DATA_INIT;
                lat_addrs     <= (others => '0');
                lat_wdata     <= (others => '0');
                lat_exec      <= (others => '0');
                lat_is_write  <= '0';
                pending_mask  <= (others => '0');
                cur_line      <= (others => '0');
                lane_hit_mask <= (others => '0');
                result_data   <= (others => '0');
            else
                -- Default: clear single-cycle pulses
                done_valid_r <= '0';

                case state is
                    -------------------------------------------------------
                    -- COAL_IDLE: accept new request
                    -------------------------------------------------------
                    when COAL_IDLE =>
                        req_ready_r     <= '1';
                        rd_req_r.valid  <= '0';
                        wr_req_r.valid  <= '0';
                        wr_data_r.valid <= '0';
                        done_fault_r    <= '0';

                        if req_valid = '1' and req_ready_r = '1' then
                            lat_addrs    <= req_addrs;
                            lat_wdata    <= req_wdata;
                            lat_exec     <= req_exec;
                            lat_is_write <= req_is_write;
                            pending_mask <= req_exec;
                            result_data  <= (others => '0');
                            req_ready_r  <= '0';
                            state        <= COAL_FIND;
                        end if;

                    -------------------------------------------------------
                    -- COAL_FIND: pick first pending lane, compute hit mask
                    -------------------------------------------------------
                    when COAL_FIND =>
                        -- Find first set bit in pending_mask
                        first_lane := -1;
                        for i in 0 to NUM_LANES-1 loop
                            if pending_mask(i) = '1' then
                                first_lane := i;
                                exit;
                            end if;
                        end loop;

                        if first_lane = -1 then
                            -- No pending lanes
                            state <= COAL_DONE;
                        else
                            -- Extract address of first pending lane (for-loop mux)
                            lane_addr := (others => '0');
                            for k in 0 to NUM_LANES-1 loop
                                if k = first_lane then
                                    lane_addr := lat_addrs(k*64+63 downto k*64);
                                end if;
                            end loop;
                            -- Compute cache-line-aligned base (16-byte aligned)
                            cur_line <= lane_addr(63 downto 4) & "0000";
                            cur_tag  := lane_addr(63 downto 4);

                            -- Find all pending lanes that map to same cache line
                            hit_mask_v := (others => '0');
                            for i in 0 to NUM_LANES-1 loop
                                if pending_mask(i) = '1' then
                                    check_addr := lat_addrs(i*64+63 downto i*64);
                                    if check_addr(63 downto 4) = cur_tag then
                                        hit_mask_v(i) := '1';
                                    end if;
                                end if;
                            end loop;
                            lane_hit_mask <= hit_mask_v;

                            if lat_is_write = '1' then
                                state <= COAL_WRITE_REQ;
                            else
                                state <= COAL_READ_REQ;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- COAL_READ_REQ: issue single-beat DMA read
                    -------------------------------------------------------
                    when COAL_READ_REQ =>
                        rd_req_r.valid <= '1';
                        rd_req_r.addr  <= cur_line;
                        rd_req_r.len   <= std_logic_vector(to_unsigned(1, 9));

                        if rd_req_r.valid = '1' and coal_rd_resp.ready = '1' then
                            rd_req_r.valid <= '0';
                            state <= COAL_READ_DATA;
                        end if;

                    -------------------------------------------------------
                    -- COAL_READ_DATA: receive beat, scatter to lanes
                    -------------------------------------------------------
                    when COAL_READ_DATA =>
                        if coal_rd_resp.data_valid = '1' then
                            -- Scatter: for each hit lane, extract 32 bits
                            -- from the 128-bit beat at addr(3:2)*32
                            for i in 0 to NUM_LANES-1 loop
                                if lane_hit_mask(i) = '1' then
                                    lane_addr := lat_addrs(i*64+63 downto i*64);
                                    byte_off := safe_to_int(lane_addr(3 downto 2));
                                    -- For-loop mux for variable byte_off
                                    for j in 0 to 3 loop
                                        if j = byte_off then
                                            result_data(i*32+31 downto i*32) <=
                                                coal_rd_resp.data(j*32+31 downto j*32);
                                        end if;
                                    end loop;
                                end if;
                            end loop;

                            if coal_rd_resp.rresp_error = '1' then
                                done_fault_r <= '1';
                            end if;

                            state <= COAL_ADVANCE;
                        end if;

                    -------------------------------------------------------
                    -- COAL_WRITE_REQ: build beat data and strobes, issue
                    -------------------------------------------------------
                    when COAL_WRITE_REQ =>
                        wr_req_r.valid <= '1';
                        wr_req_r.addr  <= cur_line;
                        wr_req_r.len   <= std_logic_vector(to_unsigned(1, 9));

                        -- Build 128-bit data beat and 16-byte strobe
                        wr_beat := (others => '0');
                        wr_strb := (others => '0');
                        for i in 0 to NUM_LANES-1 loop
                            if lane_hit_mask(i) = '1' then
                                lane_addr := lat_addrs(i*64+63 downto i*64);
                                byte_off := safe_to_int(lane_addr(3 downto 2));
                                -- For-loop mux for variable byte_off
                                for j in 0 to 3 loop
                                    if j = byte_off then
                                        wr_beat(j*32+31 downto j*32) :=
                                            lat_wdata(i*32+31 downto i*32);
                                        wr_strb(j*4+3 downto j*4) := "1111";
                                    end if;
                                end loop;
                            end if;
                        end loop;

                        if wr_req_r.valid = '1' and coal_wr_resp.req_ready = '1' then
                            wr_req_r.valid  <= '0';
                            wr_data_r.valid <= '1';
                            wr_data_r.data  <= wr_beat;
                            wr_data_r.strb  <= wr_strb;
                            wr_data_r.last  <= '1';
                            state <= COAL_WRITE_DATA;
                        end if;

                    -------------------------------------------------------
                    -- COAL_WRITE_DATA: send data beat
                    -------------------------------------------------------
                    when COAL_WRITE_DATA =>
                        if wr_data_r.valid = '1' and coal_wr_resp.data_ready = '1' then
                            wr_data_r.valid <= '0';
                            state <= COAL_WRITE_RESP;
                        end if;

                    -------------------------------------------------------
                    -- COAL_WRITE_RESP: wait for write response
                    -------------------------------------------------------
                    when COAL_WRITE_RESP =>
                        if coal_wr_resp.bresp_valid = '1' then
                            if coal_wr_resp.bresp_error = '1' then
                                done_fault_r <= '1';
                            end if;
                            state <= COAL_ADVANCE;
                        end if;

                    -------------------------------------------------------
                    -- COAL_ADVANCE: clear serviced lanes, loop or finish
                    -------------------------------------------------------
                    when COAL_ADVANCE =>
                        pending_mask <= pending_mask and not lane_hit_mask;

                        if (pending_mask and not lane_hit_mask) =
                           (pending_mask'range => '0') then
                            state <= COAL_DONE;
                        else
                            state <= COAL_FIND;
                        end if;

                    -------------------------------------------------------
                    -- COAL_DONE: pulse done, return to idle
                    -------------------------------------------------------
                    when COAL_DONE =>
                        done_valid_r <= '1';
                        state        <= COAL_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
