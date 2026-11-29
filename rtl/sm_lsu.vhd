-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_lsu.vhd
-- Standard: VHDL-2008
-- SM Load/Store Unit: serial (one-lane-at-a-time) memory access for Phase 6.
-- Supports LDW/LDB/LDH/STW/STB/STH/LDP via DMA read/write channels.
-- Phase 7 will add lane coalescing.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;
use work.safe_numeric_pkg.all;

entity sm_lsu is
    generic (
        NUM_LANES : positive := 16
    );
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Request interface (from execution pipeline)
        req_valid   : in  std_logic;
        req_op      : in  std_logic_vector(7 downto 0);
        req_rd_idx  : in  std_logic_vector(5 downto 0);
        req_base    : in  std_logic_vector(63 downto 0);
        req_size    : in  std_logic_vector(63 downto 0);
        req_offsets : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        req_wdata   : in  std_logic_vector(NUM_LANES*32-1 downto 0);
        req_exec    : in  std_logic_vector(NUM_LANES-1 downto 0);
        req_ready   : out std_logic;

        -- Response interface (to writeback)
        resp_valid  : out std_logic;
        resp_data   : out std_logic_vector(NUM_LANES*32-1 downto 0);
        resp_rd_idx : out std_logic_vector(5 downto 0);
        resp_fault  : out std_logic;

        -- DMA read channel
        dma_rd_req  : out dma_rd_req_t;
        dma_rd_resp : in  dma_rd_resp_t;

        -- DMA write channel
        dma_wr_req  : out dma_wr_req_t;
        dma_wr_data : out dma_wr_data_t;
        dma_wr_resp : in  dma_wr_resp_t;

        -- Scoreboard interface
        sb_set_valid : out std_logic;
        sb_set_mask  : out std_logic_vector(63 downto 0);
        sb_clr_valid : out std_logic;
        sb_clr_mask  : out std_logic_vector(63 downto 0);

        -- Debug: LSU state (for FPGA instrumentation)
        dbg_lsu_state : out std_logic_vector(3 downto 0)
    );
end entity sm_lsu;

architecture rtl of sm_lsu is

    type lsu_state_t is (
        LSU_IDLE,
        LSU_CHECK,
        LSU_READ_REQ,
        LSU_READ_DATA,
        LSU_WRITE_REQ,
        LSU_WRITE_DATA,
        LSU_WRITE_RESP,
        LSU_DONE,
        LSU_FAULT
    );

    signal state : lsu_state_t := LSU_IDLE;

    -- Latched request
    signal lat_op      : std_logic_vector(7 downto 0)              := (others => '0');
    signal lat_rd_idx  : std_logic_vector(5 downto 0)              := (others => '0');
    signal lat_base    : unsigned(63 downto 0)                     := (others => '0');
    signal lat_size    : unsigned(63 downto 0)                     := (others => '0');
    signal lat_offsets : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lat_wdata   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lat_exec    : std_logic_vector(NUM_LANES-1 downto 0)    := (others => '0');

    -- Lane processing state
    signal lane_idx       : natural range 0 to NUM_LANES := 0;
    signal result_data    : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal is_store       : std_logic := '0';
    signal is_load        : std_logic := '0';
    signal fault_detected : std_logic := '0';

    -- Computed virtual address for current lane
    signal cur_va : unsigned(63 downto 0) := (others => '0');

    -- Output registers
    signal req_ready_r   : std_logic       := '0';
    signal resp_valid_r  : std_logic       := '0';
    signal resp_data_r   : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal resp_rd_idx_r : std_logic_vector(5 downto 0)              := (others => '0');
    signal resp_fault_r  : std_logic       := '0';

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

    signal sb_set_valid_r : std_logic                      := '0';
    signal sb_set_mask_r  : std_logic_vector(63 downto 0)  := (others => '0');
    signal sb_clr_valid_r : std_logic                      := '0';
    signal sb_clr_mask_r  : std_logic_vector(63 downto 0)  := (others => '0');

begin

    -- Concurrent output assignments
    req_ready   <= req_ready_r;
    resp_valid  <= resp_valid_r;
    resp_data   <= resp_data_r;
    resp_rd_idx <= resp_rd_idx_r;
    resp_fault  <= resp_fault_r;
    dma_rd_req  <= (valid => rr_valid, addr => rr_addr, len => rr_len);
    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wd_valid, data => wd_data, strb => wd_strb,
                    last => wd_last);
    sb_set_valid <= sb_set_valid_r;
    sb_set_mask  <= sb_set_mask_r;
    sb_clr_valid <= sb_clr_valid_r;
    sb_clr_mask  <= sb_clr_mask_r;

    process(clk)
        variable v_offset   : unsigned(31 downto 0);
        variable v_va       : unsigned(63 downto 0);
        variable v_byte_off : natural range 0 to 15;
        variable v_bit_off  : natural;
        variable v_lane_lo  : natural;
        variable v_lane_hi  : natural;
        variable v_sb_mask  : std_logic_vector(63 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          <= LSU_IDLE;
                req_ready_r    <= '0';
                resp_valid_r   <= '0';
                resp_data_r    <= (others => '0');
                resp_rd_idx_r  <= (others => '0');
                resp_fault_r   <= '0';
                rr_valid       <= '0';
                rr_addr        <= (others => '0');
                rr_len         <= (others => '0');
                wr_valid       <= '0';
                wr_addr        <= (others => '0');
                wr_len         <= (others => '0');
                wd_valid       <= '0';
                wd_data        <= (others => '0');
                wd_strb        <= (others => '0');
                wd_last        <= '0';
                sb_set_valid_r <= '0';
                sb_set_mask_r  <= (others => '0');
                sb_clr_valid_r <= '0';
                sb_clr_mask_r  <= (others => '0');
                lat_op         <= (others => '0');
                lat_rd_idx     <= (others => '0');
                lat_base       <= (others => '0');
                lat_size       <= (others => '0');
                lat_offsets    <= (others => '0');
                lat_wdata      <= (others => '0');
                lat_exec       <= (others => '0');
                lane_idx       <= 0;
                result_data    <= (others => '0');
                is_store       <= '0';
                is_load        <= '0';
                fault_detected <= '0';
                cur_va         <= (others => '0');
            else
                -- Default: clear one-cycle pulses
                sb_set_valid_r <= '0';
                sb_clr_valid_r <= '0';
                resp_valid_r   <= '0';
                resp_fault_r   <= '0';

                case state is
                    -------------------------------------------------------
                    -- IDLE: accept new request
                    -------------------------------------------------------
                    when LSU_IDLE =>
                        req_ready_r     <= '1';
                        rr_valid  <= '0';
                        wr_valid  <= '0';
                        wd_valid  <= '0';

                        if req_valid = '1' and req_ready_r = '1' then
                            req_ready_r <= '0';

                            -- Latch inputs
                            lat_op      <= req_op;
                            lat_rd_idx  <= req_rd_idx;
                            lat_base    <= unsigned(req_base);
                            lat_size    <= unsigned(req_size);
                            lat_offsets <= req_offsets;
                            lat_wdata   <= req_wdata;
                            lat_exec    <= req_exec;

                            -- Clear accumulator
                            result_data    <= (others => '0');
                            fault_detected <= '0';
                            lane_idx       <= 0;

                            -- Decode opcode
                            if req_op = ISA_STW or req_op = ISA_STB or
                               req_op = ISA_STH then
                                is_store <= '1';
                                is_load  <= '0';
                            else
                                is_store <= '0';
                                is_load  <= '1';
                            end if;

                            -- For loads, set scoreboard pending
                            if req_op /= ISA_STW and req_op /= ISA_STB and
                               req_op /= ISA_STH then
                                v_sb_mask := (others => '0');
                                v_sb_mask(safe_to_nat(unsigned(req_rd_idx))) := '1';
                                sb_set_valid_r <= '1';
                                sb_set_mask_r  <= v_sb_mask;
                            end if;

                            state <= LSU_CHECK;
                        end if;

                    -------------------------------------------------------
                    -- CHECK: find next active lane, bounds-check
                    -------------------------------------------------------
                    when LSU_CHECK =>
                        if lane_idx >= NUM_LANES then
                            -- All lanes processed
                            state <= LSU_DONE;
                        elsif lat_exec(lane_idx) = '0' then
                            -- Skip inactive lane
                            lane_idx <= lane_idx + 1;
                        else
                            -- Active lane: compute VA and bounds-check
                            -- For-loop mux for variable lane_idx
                            v_offset := (others => '0');
                            for k in 0 to NUM_LANES-1 loop
                                if k = lane_idx then
                                    v_offset := unsigned(
                                        lat_offsets(k*32+31 downto k*32));
                                end if;
                            end loop;
                            v_va := lat_base + resize(v_offset, 64);

                            -- Bounds check: offset must be < size
                            if resize(v_offset, 64) >= lat_size then
                                fault_detected <= '1';
                                state <= LSU_FAULT;
                            else
                                cur_va <= v_va;
                                if is_store = '1' then
                                    state <= LSU_WRITE_REQ;
                                else
                                    state <= LSU_READ_REQ;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- READ_REQ: issue DMA read for current lane
                    -------------------------------------------------------
                    when LSU_READ_REQ =>
                        rr_valid <= '1';
                        rr_addr  <= std_logic_vector(
                            cur_va(63 downto 4) & "0000");
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= LSU_READ_DATA;
                        end if;

                    -------------------------------------------------------
                    -- READ_DATA: receive data, extract lane word
                    -------------------------------------------------------
                    when LSU_READ_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_detected <= '1';
                                state <= LSU_FAULT;
                            else
                                v_byte_off := safe_to_nat(cur_va(3 downto 0));

                                if lat_op = ISA_LDW or lat_op = ISA_LDP then
                                    -- 4 bytes: extract 32-bit word at va(3:2)*32
                                    v_bit_off := safe_to_nat(cur_va(3 downto 2));
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            for kb in 0 to 3 loop
                                                if kb = v_bit_off then
                                                    result_data(kl*32+31 downto kl*32) <=
                                                        dma_rd_resp.data(kb*32+31 downto kb*32);
                                                end if;
                                            end loop;
                                        end if;
                                    end loop;
                                elsif lat_op = ISA_LDH then
                                    -- 2 bytes: extract 16-bit halfword, zero-extend
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            for kb in 0 to 7 loop
                                                if kb = (v_byte_off / 2) then
                                                    result_data(kl*32+31 downto kl*32) <=
                                                        x"0000" &
                                                        dma_rd_resp.data(kb*16+15 downto kb*16);
                                                end if;
                                            end loop;
                                        end if;
                                    end loop;
                                elsif lat_op = ISA_LDB then
                                    -- 1 byte: extract byte, zero-extend
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            for kb in 0 to 15 loop
                                                if kb = v_byte_off then
                                                    result_data(kl*32+31 downto kl*32) <=
                                                        x"000000" &
                                                        dma_rd_resp.data(kb*8+7 downto kb*8);
                                                end if;
                                            end loop;
                                        end if;
                                    end loop;
                                end if;

                                -- Advance to next lane
                                lane_idx <= lane_idx + 1;
                                state    <= LSU_CHECK;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- WRITE_REQ: issue DMA write for current lane
                    -------------------------------------------------------
                    when LSU_WRITE_REQ =>
                        wr_valid <= '1';
                        wr_addr  <= std_logic_vector(
                            cur_va(63 downto 4) & "0000");
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if wr_valid = '1' and dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= LSU_WRITE_DATA;
                        end if;

                    -------------------------------------------------------
                    -- WRITE_DATA: send write data beat with strobes
                    -------------------------------------------------------
                    when LSU_WRITE_DATA =>
                        v_byte_off := safe_to_nat(cur_va(3 downto 0));

                        wd_valid <= '1';
                        wd_last  <= '1';
                        wd_data  <= (others => '0');
                        wd_strb  <= (others => '0');

                        if lat_op = ISA_STW then
                            -- 4 bytes: word-aligned within 16-byte beat
                            v_bit_off := safe_to_nat(cur_va(3 downto 2));
                            for kb in 0 to 3 loop
                                if kb = v_bit_off then
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            wd_data(kb*32+31 downto kb*32) <=
                                                lat_wdata(kl*32+31 downto kl*32);
                                        end if;
                                    end loop;
                                    wd_strb(kb*4+3 downto kb*4) <= "1111";
                                end if;
                            end loop;
                        elsif lat_op = ISA_STH then
                            -- 2 bytes: halfword-aligned within 16-byte beat
                            v_byte_off := safe_to_nat(cur_va(3 downto 1));
                            for kb in 0 to 7 loop
                                if kb = v_byte_off then
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            wd_data(kb*16+15 downto kb*16) <=
                                                lat_wdata(kl*32+15 downto kl*32);
                                        end if;
                                    end loop;
                                    wd_strb(kb*2+1 downto kb*2) <= "11";
                                end if;
                            end loop;
                        elsif lat_op = ISA_STB then
                            -- 1 byte
                            for kb in 0 to 15 loop
                                if kb = v_byte_off then
                                    for kl in 0 to NUM_LANES-1 loop
                                        if kl = lane_idx then
                                            wd_data(kb*8+7 downto kb*8) <=
                                                lat_wdata(kl*32+7 downto kl*32);
                                        end if;
                                    end loop;
                                    wd_strb(kb) <= '1';
                                end if;
                            end loop;
                        end if;

                        if wd_valid = '1' and dma_wr_resp.data_ready = '1' then
                            wd_valid <= '0';
                            state <= LSU_WRITE_RESP;
                        end if;

                    -------------------------------------------------------
                    -- WRITE_RESP: wait for write completion
                    -------------------------------------------------------
                    when LSU_WRITE_RESP =>
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                fault_detected <= '1';
                                state <= LSU_FAULT;
                            else
                                lane_idx <= lane_idx + 1;
                                state    <= LSU_CHECK;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- DONE: output response
                    -------------------------------------------------------
                    when LSU_DONE =>
                        resp_valid_r  <= '1';
                        resp_data_r   <= result_data;
                        resp_rd_idx_r <= lat_rd_idx;
                        resp_fault_r  <= '0';

                        -- Clear scoreboard for loads
                        if is_load = '1' then
                            v_sb_mask := (others => '0');
                            v_sb_mask(safe_to_nat(unsigned(lat_rd_idx))) := '1';
                            sb_clr_valid_r <= '1';
                            sb_clr_mask_r  <= v_sb_mask;
                        end if;

                        state <= LSU_IDLE;

                    -------------------------------------------------------
                    -- FAULT: output fault response
                    -------------------------------------------------------
                    when LSU_FAULT =>
                        resp_valid_r  <= '1';
                        resp_fault_r  <= '1';
                        resp_data_r   <= (others => '0');
                        resp_rd_idx_r <= lat_rd_idx;

                        -- Clear scoreboard if load was pending
                        if is_load = '1' then
                            v_sb_mask := (others => '0');
                            v_sb_mask(safe_to_nat(unsigned(lat_rd_idx))) := '1';
                            sb_clr_valid_r <= '1';
                            sb_clr_mask_r  <= v_sb_mask;
                        end if;

                        state <= LSU_IDLE;

                end case;
            end if;
        end if;
    end process;

    -- Debug LSU state encoding (concurrent)
    with state select dbg_lsu_state <=
        "0000" when LSU_IDLE,
        "0001" when LSU_CHECK,
        "0010" when LSU_READ_REQ,
        "0011" when LSU_READ_DATA,
        "0100" when LSU_WRITE_REQ,
        "0101" when LSU_WRITE_DATA,
        "0110" when LSU_WRITE_RESP,
        "0111" when LSU_DONE,
        "1000" when LSU_FAULT,
        "1111" when others;

end architecture rtl;
