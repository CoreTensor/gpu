-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- cmd_streamer.vhd
-- Standard: VHDL-2008
-- Parameterized command streamer: fetches commands from ring buffer via DMA,
-- parses headers, handles IB call/return stack, dispatches decoded commands.
-- Instantiate 3x for GFXC, ASYNC_C, COPY engines.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;
use work.safe_numeric_pkg.all;

entity cmd_streamer is
    generic (
        ENGINE_ID : std_logic_vector(7 downto 0) := ENGINE_GFXC
    );
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;

        -- Queue grant interface (from queue_manager)
        queue_valid    : in  std_logic;
        queue_qid      : in  std_logic_vector(4 downto 0);
        queue_ring_base: in  std_logic_vector(63 downto 0);
        queue_ring_size: in  std_logic_vector(31 downto 0);
        queue_rptr     : in  std_logic_vector(31 downto 0);
        queue_wptr     : in  std_logic_vector(31 downto 0);
        queue_accept   : out std_logic;
        queue_release  : out std_logic;
        queue_new_rptr : out std_logic_vector(31 downto 0);

        -- DMA read interface (to arbiter)
        dma_rd_req     : out dma_rd_req_t;
        dma_rd_resp    : in  dma_rd_resp_t;

        -- Command output (to engine, Phase 3+)
        cmd_valid      : out std_logic;
        cmd_header     : out cmd_header_t;
        cmd_data       : out std_logic_vector(255 downto 0);
        cmd_ready      : in  std_logic
    );
end entity cmd_streamer;

architecture rtl of cmd_streamer is

    type cs_state_t is (
        CS_IDLE,           -- Wait for queue grant
        CS_ACCEPT,         -- Accept queue, latch context
        CS_FETCH_HDR,      -- DMA read header beat (16 bytes)
        CS_WAIT_HDR,       -- Wait for DMA data
        CS_DECODE,         -- Decode header
        CS_FETCH_PAYLOAD,  -- DMA read payload beat
        CS_WAIT_PAYLOAD,   -- Wait for DMA data
        CS_DISPATCH,       -- Output command to engine
        CS_NOP_DONE,       -- NOP: just advance rptr
        CS_IB_PUSH,        -- Indirect buffer: save context, switch ring
        CS_RELEASE         -- Release queue back to manager
    );

    signal state : cs_state_t := CS_IDLE;

    -- Current ring context
    signal ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal ring_size : std_logic_vector(31 downto 0) := (others => '0');
    signal rptr      : unsigned(31 downto 0) := (others => '0');
    signal wptr      : unsigned(31 downto 0) := (others => '0');
    signal cur_qid   : std_logic_vector(4 downto 0) := (others => '0');

    -- Current command header — individual signals (GHDL workaround)
    signal cur_opcode  : std_logic_vector(7 downto 0) := (others => '0');
    signal cur_engine  : std_logic_vector(7 downto 0) := (others => '0');
    signal cur_len_dw  : std_logic_vector(7 downto 0) := (others => '0');
    signal cur_flags   : std_logic_vector(7 downto 0) := (others => '0');

    signal cur_data    : std_logic_vector(255 downto 0) := (others => '0');
    signal hdr_word    : std_logic_vector(31 downto 0) := (others => '0');
    signal payload_dw  : unsigned(7 downto 0) := (others => '0');  -- remaining payload DWORDs
    signal payload_idx : natural range 0 to 15 := 0;

    -- Decoder wires
    signal dec_header       : cmd_header_t;
    signal dec_valid_opcode : std_logic;
    signal dec_engine_match : std_logic;

    -- IB stack (4-deep) — individual signal arrays (GHDL workaround)
    type slv64_array_t is array (natural range <>) of
        std_logic_vector(63 downto 0);
    type slv32_array_t is array (natural range <>) of
        std_logic_vector(31 downto 0);
    type u32_array_t is array (natural range <>) of
        unsigned(31 downto 0);

    signal ib_ring_base : slv64_array_t(0 to GPU_IB_STACK_DEPTH - 1)
                              := (others => (others => '0'));
    signal ib_ring_size : slv32_array_t(0 to GPU_IB_STACK_DEPTH - 1)
                              := (others => (others => '0'));
    signal ib_rptr      : u32_array_t(0 to GPU_IB_STACK_DEPTH - 1)
                              := (others => (others => '0'));
    signal ib_wptr      : u32_array_t(0 to GPU_IB_STACK_DEPTH - 1)
                              := (others => (others => '0'));
    signal ib_depth : natural range 0 to GPU_IB_STACK_DEPTH := 0;

    -- DMA request — individual signals (GHDL workaround)
    signal dr_valid : std_logic := '0';
    signal dr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal dr_len   : std_logic_vector(8 downto 0) := (others => '0');

    -- Output registers — individual signals (GHDL workaround)
    signal cmd_valid_r      : std_logic := '0';
    signal cmd_hdr_opcode_r : std_logic_vector(7 downto 0) := (others => '0');
    signal cmd_hdr_engine_r : std_logic_vector(7 downto 0) := (others => '0');
    signal cmd_hdr_len_dw_r : std_logic_vector(7 downto 0) := (others => '0');
    signal cmd_hdr_flags_r  : std_logic_vector(7 downto 0) := (others => '0');
    signal cmd_data_r       : std_logic_vector(255 downto 0) := (others => '0');
    signal q_accept_r       : std_logic := '0';
    signal q_release_r      : std_logic := '0';
    signal q_new_rptr_r     : std_logic_vector(31 downto 0) := (others => '0');

    -- Advance rptr by N bytes (monotonic, no wrap)
    function advance_rptr(rp : unsigned; n : natural) return unsigned is
    begin
        return rp + to_unsigned(n, 32);
    end function;

    -- Ring offset: rptr mod ring_size (for DMA address calculation)
    -- Uses masking (ring_size must be power-of-2)
    function ring_offset(rp : unsigned;
                        rsz : std_logic_vector) return unsigned is
    begin
        -- synthesis translate_off
        assert (unsigned(rsz) and (unsigned(rsz) - 1)) = 0
            report "ring_size must be power of 2" severity failure;
        -- synthesis translate_on
        return resize(rp and (unsigned(rsz) - 1), 32);
    end function;

begin

    ---------------------------------------------------------------------------
    -- Concurrent record aggregation (GHDL workaround)
    ---------------------------------------------------------------------------
    dma_rd_req <= (valid => dr_valid, addr => dr_addr, len => dr_len);

    cmd_valid  <= cmd_valid_r;
    cmd_header <= (opcode => cmd_hdr_opcode_r, engine => cmd_hdr_engine_r,
                   len_dw => cmd_hdr_len_dw_r, flags  => cmd_hdr_flags_r);
    cmd_data   <= cmd_data_r;

    queue_accept   <= q_accept_r;
    queue_release  <= q_release_r;
    queue_new_rptr <= q_new_rptr_r;

    -- Instantiate decoder
    u_dec : entity work.cmd_decoder
        port map (
            header_word  => hdr_word,
            engine_id    => ENGINE_ID,
            header       => dec_header,
            valid_opcode => dec_valid_opcode,
            engine_match => dec_engine_match
        );

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          <= CS_IDLE;
                dr_valid       <= '0';
                dr_addr        <= (others => '0');
                dr_len         <= (others => '0');
                q_accept_r     <= '0';
                q_release_r    <= '0';
                q_new_rptr_r   <= (others => '0');
                cmd_valid_r    <= '0';
                cmd_hdr_opcode_r <= (others => '0');
                cmd_hdr_engine_r <= (others => '0');
                cmd_hdr_len_dw_r <= (others => '0');
                cmd_hdr_flags_r  <= (others => '0');
                cmd_data_r     <= (others => '0');
                ring_base      <= (others => '0');
                ring_size      <= (others => '0');
                rptr           <= (others => '0');
                wptr           <= (others => '0');
                cur_qid        <= (others => '0');
                cur_opcode     <= (others => '0');
                cur_engine     <= (others => '0');
                cur_len_dw     <= (others => '0');
                cur_flags      <= (others => '0');
                cur_data       <= (others => '0');
                hdr_word       <= (others => '0');
                payload_dw     <= (others => '0');
                payload_idx    <= 0;
                ib_depth       <= 0;
            else
                -- Default pulse signals
                q_accept_r  <= '0';
                q_release_r <= '0';

                case state is
                    -------------------------------------------------------
                    when CS_IDLE =>
                        cmd_valid_r <= '0';
                        dr_valid    <= '0';
                        if queue_valid = '1' then
                            state <= CS_ACCEPT;
                        end if;

                    -------------------------------------------------------
                    when CS_ACCEPT =>
                        q_accept_r <= '1';
                        ring_base <= queue_ring_base;
                        ring_size <= queue_ring_size;
                        rptr      <= unsigned(queue_rptr);
                        wptr      <= unsigned(queue_wptr);
                        cur_qid   <= queue_qid;
                        state <= CS_FETCH_HDR;

                    -------------------------------------------------------
                    when CS_FETCH_HDR =>
                        -- Check if ring has data
                        if rptr = wptr then
                            -- Ring empty: check IB stack
                            if ib_depth > 0 then
                                -- Pop IB stack
                                ib_depth  <= ib_depth - 1;
                                ring_base <= ib_ring_base(ib_depth - 1);
                                ring_size <= ib_ring_size(ib_depth - 1);
                                rptr      <= ib_rptr(ib_depth - 1);
                                wptr      <= ib_wptr(ib_depth - 1);
                                -- Stay in FETCH_HDR to re-check
                            else
                                -- Truly empty, release queue
                                state <= CS_RELEASE;
                            end if;
                        else
                            -- DMA read 1 beat (16 bytes = 4 DWORDs) from ring_base + offset
                            dr_valid <= '1';
                            dr_addr  <= std_logic_vector(
                                unsigned(ring_base) + ring_offset(rptr, ring_size));
                            dr_len   <= std_logic_vector(to_unsigned(1, 9));
                            state <= CS_WAIT_HDR;
                        end if;

                    -------------------------------------------------------
                    when CS_WAIT_HDR =>
                        if dma_rd_resp.ready = '1' then
                            dr_valid <= '0';
                        end if;
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                dr_valid <= '0';
                                state <= CS_RELEASE;
                            else
                                -- First DWORD is header
                                hdr_word <= dma_rd_resp.data(31 downto 0);
                                -- Save remaining DWORDs as potential payload
                                cur_data(31 downto 0)  <= dma_rd_resp.data(63 downto 32);
                                cur_data(63 downto 32) <= dma_rd_resp.data(95 downto 64);
                                cur_data(95 downto 64) <= dma_rd_resp.data(127 downto 96);
                                state <= CS_DECODE;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when CS_DECODE =>
                        cur_opcode <= dec_header.opcode;
                        cur_engine <= dec_header.engine;
                        cur_len_dw <= dec_header.len_dw;
                        cur_flags  <= dec_header.flags;
                        -- payload_dw = len_dw - 1 (subtract header DWORD)
                        if unsigned(dec_header.len_dw) > 1 then
                            payload_dw <= unsigned(dec_header.len_dw) - 2;
                            -- We already got 3 DWORDs of payload from header beat
                            payload_idx <= 3;
                        else
                            payload_dw <= (others => '0');
                            payload_idx <= 0;
                        end if;

                        if dec_header.opcode = OPC_NOP then
                            state <= CS_NOP_DONE;
                        elsif dec_header.opcode = OPC_INDIRECT_BUFFER then
                            state <= CS_IB_PUSH;
                        elsif unsigned(dec_header.len_dw) > 4 then
                            -- Need more payload (>4 DW total, >3 DW payload)
                            state <= CS_FETCH_PAYLOAD;
                        else
                            -- All payload fits in first beat
                            state <= CS_DISPATCH;
                        end if;

                    -------------------------------------------------------
                    when CS_FETCH_PAYLOAD =>
                        -- Fetch next 16-byte beat (offset derived from payload_idx)
                        dr_valid <= '1';
                        dr_addr  <= std_logic_vector(
                            unsigned(ring_base) + ring_offset(
                                rptr + to_unsigned((payload_idx + 1) * 4, 32),
                                ring_size));
                        dr_len   <= std_logic_vector(to_unsigned(1, 9));
                        state <= CS_WAIT_PAYLOAD;

                    -------------------------------------------------------
                    when CS_WAIT_PAYLOAD =>
                        if dma_rd_resp.ready = '1' then
                            dr_valid <= '0';
                        end if;
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                dr_valid <= '0';
                                state <= CS_RELEASE;
                            else
                                -- Store additional payload DWORDs
                                for i in 0 to 3 loop
                                    if payload_idx + i < 8 then
                                        cur_data((payload_idx + i) * 32 + 31 downto
                                                 (payload_idx + i) * 32) <=
                                            dma_rd_resp.data(i * 32 + 31 downto i * 32);
                                    end if;
                                end loop;
                                payload_idx <= payload_idx + 4;
                                -- Loop for more payload if bus has room and command has more data
                                if payload_idx + 4 < 8 and
                                   safe_to_nat(unsigned(cur_len_dw)) > payload_idx + 5 then
                                    state <= CS_FETCH_PAYLOAD;
                                else
                                    state <= CS_DISPATCH;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when CS_DISPATCH =>
                        cmd_valid_r      <= '1';
                        cmd_hdr_opcode_r <= cur_opcode;
                        cmd_hdr_engine_r <= cur_engine;
                        cmd_hdr_len_dw_r <= cur_len_dw;
                        cmd_hdr_flags_r  <= cur_flags;
                        cmd_data_r       <= cur_data;
                        -- Wait until cmd_valid was visibly high before
                        -- completing handshake (avoid set+clear same cycle)
                        if cmd_valid_r = '1' and cmd_ready = '1' then
                            cmd_valid_r <= '0';
                            -- Advance rptr by len_dw * 4 bytes
                            rptr <= advance_rptr(rptr,
                                safe_to_nat(unsigned(cur_len_dw)) * 4);
                            state <= CS_FETCH_HDR;
                        end if;

                    -------------------------------------------------------
                    when CS_NOP_DONE =>
                        -- Advance rptr by len_dw * 4 (usually 4 bytes for NOP)
                        rptr <= advance_rptr(rptr,
                            safe_to_nat(unsigned(cur_len_dw)) * 4);
                        state <= CS_FETCH_HDR;

                    -------------------------------------------------------
                    when CS_IB_PUSH =>
                        if ib_depth < GPU_IB_STACK_DEPTH then
                            -- Push current context
                            ib_ring_base(ib_depth) <= ring_base;
                            ib_ring_size(ib_depth) <= ring_size;
                            ib_rptr(ib_depth) <=
                                advance_rptr(rptr,
                                    safe_to_nat(unsigned(cur_len_dw)) * 4);
                            ib_wptr(ib_depth) <= wptr;
                            ib_depth <= ib_depth + 1;

                            -- Switch to IB ring
                            -- Payload: DW1=ib_base_lo, DW2=ib_base_hi, DW3=ib_size
                            ring_base <= cur_data(63 downto 32) &
                                        cur_data(31 downto 0);
                            ring_size <= cur_data(95 downto 64);
                            rptr      <= (others => '0');
                            wptr      <= unsigned(cur_data(95 downto 64));  -- full ring
                        end if;
                        state <= CS_FETCH_HDR;

                    -------------------------------------------------------
                    when CS_RELEASE =>
                        q_new_rptr_r <= std_logic_vector(rptr);
                        q_release_r  <= '1';
                        state <= CS_IDLE;

                    when others =>
                        state <= CS_IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
