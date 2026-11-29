-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_atomics.vhd
-- Standard: VHDL-2008
-- GPU atomic memory operations: serial per-lane read-modify-write.
-- Supports ISA_ATOM_ADD (atomic add) and ISA_ATOM_CAS (compare-and-swap).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity sm_atomics is
    generic (
        NUM_LANES : positive := 16
    );
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Request interface
        req_valid   : in  std_logic;
        req_op      : in  std_logic_vector(7 downto 0);
        req_addrs   : in  std_logic_vector(NUM_LANES*64-1 downto 0);
        req_data    : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        req_cmp     : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        req_exec    : in  std_logic_vector(NUM_LANES-1 downto 0);
        req_ready   : out std_logic;

        -- Response interface
        resp_valid  : out std_logic;
        resp_data   : out std_logic_vector(NUM_LANES*32-1 downto 0);

        -- DMA channels
        dma_rd_req  : out dma_rd_req_t;
        dma_rd_resp : in  dma_rd_resp_t;
        dma_wr_req  : out dma_wr_req_t;
        dma_wr_data : out dma_wr_data_t;
        dma_wr_resp : in  dma_wr_resp_t
    );
end entity sm_atomics;

architecture rtl of sm_atomics is

    type at_state_t is (
        AT_IDLE,
        AT_FIND_LANE,
        AT_READ_REQ,
        AT_READ_DATA,
        AT_COMPUTE,
        AT_WRITE_REQ,
        AT_WRITE_DATA,
        AT_WRITE_RESP,
        AT_NEXT,
        AT_DONE,
        AT_FAULT
    );

    signal state : at_state_t := AT_IDLE;

    -- Latched inputs
    signal lat_op    : std_logic_vector(7 downto 0)                := (others => '0');
    signal lat_addrs : std_logic_vector(NUM_LANES*64-1 downto 0)   := (others => '0');
    signal lat_data  : std_logic_vector(NUM_LANES*32-1 downto 0)   := (others => '0');
    signal lat_cmp   : std_logic_vector(NUM_LANES*32-1 downto 0)   := (others => '0');
    signal lat_exec  : std_logic_vector(NUM_LANES-1 downto 0)      := (others => '0');

    -- Lane iteration
    signal lane_idx  : natural range 0 to NUM_LANES := 0;

    -- Per-lane accumulated results
    signal result_data : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');

    -- Current lane working registers
    signal cur_addr : std_logic_vector(63 downto 0) := (others => '0');
    signal old_val  : std_logic_vector(31 downto 0) := (others => '0');
    signal new_val  : std_logic_vector(31 downto 0) := (others => '0');

    -- Output registers
    signal req_ready_r  : std_logic      := '0';
    signal resp_valid_r : std_logic      := '0';
    signal resp_data_r  : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    -- DMA request signals (decomposed — GHDL synthesis workaround)
    signal rr_valid : std_logic := '0';
    signal rr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal rr_len   : std_logic_vector(8 downto 0)  := (others => '0');
    signal wr_valid : std_logic := '0';
    signal wr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wr_len   : std_logic_vector(8 downto 0)  := (others => '0');
    signal wd_valid : std_logic := '0';
    signal wd_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal wd_strb  : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_last  : std_logic := '0';

begin

    -- Concurrent output assignments
    req_ready   <= req_ready_r;
    resp_valid  <= resp_valid_r;
    resp_data   <= resp_data_r;
    dma_rd_req  <= (valid => rr_valid, addr => rr_addr, len => rr_len);
    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wd_valid, data => wd_data, strb => wd_strb,
                    last => wd_last);

    process(clk)
        variable v_lane       : natural range 0 to NUM_LANES;
        variable v_byte_off   : natural range 0 to 3;
        variable v_bit_lo     : natural;
        variable v_lane_data  : std_logic_vector(31 downto 0);
        variable v_lane_cmp   : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= AT_IDLE;
                req_ready_r  <= '0';
                resp_valid_r <= '0';
                resp_data_r  <= (others => '0');
                rr_valid     <= '0';
                rr_addr      <= (others => '0');
                rr_len       <= (others => '0');
                wr_valid     <= '0';
                wr_addr      <= (others => '0');
                wr_len       <= (others => '0');
                wd_valid     <= '0';
                wd_data      <= (others => '0');
                wd_strb      <= (others => '0');
                wd_last      <= '0';
                lat_op       <= (others => '0');
                lat_addrs    <= (others => '0');
                lat_data     <= (others => '0');
                lat_cmp      <= (others => '0');
                lat_exec     <= (others => '0');
                lane_idx     <= 0;
                result_data  <= (others => '0');
                cur_addr     <= (others => '0');
                old_val      <= (others => '0');
                new_val      <= (others => '0');
            else

                case state is
                    -------------------------------------------------------
                    -- AT_IDLE: Accept new request
                    -------------------------------------------------------
                    when AT_IDLE =>
                        resp_valid_r    <= '0';
                        rr_valid  <= '0';
                        wr_valid  <= '0';
                        wd_valid <= '0';

                        if req_valid = '1' and req_ready_r = '1' then
                            lat_op    <= req_op;
                            lat_addrs <= req_addrs;
                            lat_data  <= req_data;
                            lat_cmp   <= req_cmp;
                            lat_exec  <= req_exec;
                            lane_idx  <= 0;
                            result_data <= (others => '0');
                            req_ready_r <= '0';
                            state <= AT_FIND_LANE;
                        else
                            req_ready_r <= '1';
                        end if;

                    -------------------------------------------------------
                    -- AT_FIND_LANE: Scan for next active lane
                    -------------------------------------------------------
                    when AT_FIND_LANE =>
                        v_lane := NUM_LANES; -- default: no lane found

                        -- Scan forward for active lane (bounded for loop)
                        for i in 0 to NUM_LANES-1 loop
                            if i >= lane_idx and lat_exec(i) = '1' then
                                v_lane := i;
                                exit;
                            end if;
                        end loop;

                        if v_lane >= NUM_LANES then
                            -- No more active lanes
                            state <= AT_DONE;
                        else
                            lane_idx <= v_lane;
                            -- Extract current lane address (for-loop mux)
                            cur_addr <= (others => '0');
                            for k in 0 to NUM_LANES-1 loop
                                if k = v_lane then
                                    cur_addr <= lat_addrs(k*64+63 downto k*64);
                                end if;
                            end loop;
                            state <= AT_READ_REQ;
                        end if;

                    -------------------------------------------------------
                    -- AT_READ_REQ: Issue DMA read at 16-byte aligned addr
                    -------------------------------------------------------
                    when AT_READ_REQ =>
                        rr_valid <= '1';
                        rr_addr(63 downto 4) <= cur_addr(63 downto 4);
                        rr_addr(3 downto 0)  <= "0000";
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= AT_READ_DATA;
                        end if;

                    -------------------------------------------------------
                    -- AT_READ_DATA: Receive read data, extract 32-bit word
                    -------------------------------------------------------
                    when AT_READ_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                state <= AT_FAULT;
                            else
                                -- Byte offset within 16-byte beat: cur_addr(3:2)
                                v_byte_off := to_integer(unsigned(cur_addr(3 downto 2)));
                                -- Extract 32-bit word via for-loop mux
                                old_val <= (others => '0');
                                for k in 0 to 3 loop
                                    if k = v_byte_off then
                                        old_val <= dma_rd_resp.data(k*32+31 downto k*32);
                                    end if;
                                end loop;

                                -- Store old value into result for this lane
                                for k in 0 to NUM_LANES-1 loop
                                    if k = lane_idx then
                                        for j in 0 to 3 loop
                                            if j = v_byte_off then
                                                result_data(k*32+31 downto k*32) <=
                                                    dma_rd_resp.data(j*32+31 downto j*32);
                                            end if;
                                        end loop;
                                    end if;
                                end loop;

                                state <= AT_COMPUTE;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- AT_COMPUTE: Compute new value based on operation
                    -------------------------------------------------------
                    when AT_COMPUTE =>
                        -- Extract lane data via for-loop mux
                        v_lane_data := (others => '0');
                        v_lane_cmp  := (others => '0');
                        for k in 0 to NUM_LANES-1 loop
                            if k = lane_idx then
                                v_lane_data := lat_data(k*32+31 downto k*32);
                                v_lane_cmp  := lat_cmp(k*32+31 downto k*32);
                            end if;
                        end loop;

                        if lat_op = ISA_ATOM_ADD then
                            new_val <= std_logic_vector(
                                unsigned(old_val) + unsigned(v_lane_data));
                        elsif lat_op = ISA_ATOM_CAS then
                            if old_val = v_lane_cmp then
                                new_val <= v_lane_data;
                            else
                                new_val <= old_val;
                            end if;
                        else
                            -- Unknown op: write back unchanged
                            new_val <= old_val;
                        end if;

                        state <= AT_WRITE_REQ;

                    -------------------------------------------------------
                    -- AT_WRITE_REQ: Issue DMA write at same aligned addr
                    -------------------------------------------------------
                    when AT_WRITE_REQ =>
                        wr_valid <= '1';
                        wr_addr(63 downto 4) <= cur_addr(63 downto 4);
                        wr_addr(3 downto 0)  <= "0000";
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if wr_valid = '1' and dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= AT_WRITE_DATA;
                        end if;

                    -------------------------------------------------------
                    -- AT_WRITE_DATA: Place new_val at correct byte offset
                    -------------------------------------------------------
                    when AT_WRITE_DATA =>
                        v_byte_off := to_integer(unsigned(cur_addr(3 downto 2)));

                        wd_valid <= '1';
                        wd_last  <= '1';
                        wd_data  <= (others => '0');
                        wd_strb  <= (others => '0');
                        -- Place new_val and strobe via for-loop mux
                        for k in 0 to 3 loop
                            if k = v_byte_off then
                                wd_data(k*32+31 downto k*32) <= new_val;
                                wd_strb(k*4+3 downto k*4) <= "1111";
                            end if;
                        end loop;

                        if wd_valid = '1' and dma_wr_resp.data_ready = '1' then
                            wd_valid <= '0';
                            state <= AT_WRITE_RESP;
                        end if;

                    -------------------------------------------------------
                    -- AT_WRITE_RESP: Wait for write response
                    -------------------------------------------------------
                    when AT_WRITE_RESP =>
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                state <= AT_FAULT;
                            else
                                state <= AT_NEXT;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- AT_NEXT: Advance to next lane
                    -------------------------------------------------------
                    when AT_NEXT =>
                        lane_idx <= lane_idx + 1;
                        state <= AT_FIND_LANE;

                    -------------------------------------------------------
                    -- AT_DONE: Pulse response, return to idle
                    -------------------------------------------------------
                    when AT_DONE =>
                        resp_valid_r <= '1';
                        resp_data_r  <= result_data;
                        state <= AT_IDLE;

                    when AT_FAULT =>
                        resp_valid_r <= '1';
                        resp_data_r  <= (others => '0');
                        state <= AT_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
