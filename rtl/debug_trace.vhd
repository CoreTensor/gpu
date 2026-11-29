-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- debug_trace.vhd
-- Standard: VHDL-2008
-- GPU debug tracing and performance counters.
-- Trace ring writer: records event entries to a ring buffer in memory via DMA.
-- Performance counters: cycle, dispatch, wave-done, stall, fence counts.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity debug_trace is
    port (
        clk              : in  std_logic;
        rst              : in  std_logic;

        -- MMIO control interface
        ctrl_enable      : in  std_logic;
        ctrl_ring_base   : in  std_logic_vector(63 downto 0);
        ctrl_ring_size   : in  std_logic_vector(31 downto 0);

        -- Trace event input
        evt_valid        : in  std_logic;
        evt_vmid         : in  std_logic_vector(3 downto 0);
        evt_engine       : in  std_logic_vector(7 downto 0);
        evt_pc           : in  std_logic_vector(31 downto 0);
        evt_opcode       : in  std_logic_vector(7 downto 0);

        -- Performance counter inputs (active-high pulses)
        cnt_cycle        : in  std_logic;
        cnt_dispatch     : in  std_logic;
        cnt_wave_done    : in  std_logic;
        cnt_stall        : in  std_logic;
        cnt_fence_sig    : in  std_logic;

        -- Performance counter reads (MMIO readable)
        perf_cycles      : out std_logic_vector(63 downto 0);
        perf_dispatches  : out std_logic_vector(31 downto 0);
        perf_waves_done  : out std_logic_vector(31 downto 0);
        perf_stalls      : out std_logic_vector(63 downto 0);
        perf_fences      : out std_logic_vector(31 downto 0);

        -- DMA write channel (for trace ring writes)
        dma_wr_req       : out dma_wr_req_t;
        dma_wr_data      : out dma_wr_data_t;
        dma_wr_resp      : in  dma_wr_resp_t;

        -- Debug knobs (MMIO writable, directly exposed as outputs)
        knob_single_sm   : in  std_logic;
        knob_single_wave : in  std_logic;
        knob_no_diverge  : in  std_logic;

        -- Status
        busy             : out std_logic
    );
end entity debug_trace;

architecture rtl of debug_trace is

    type tr_state_t is (
        TR_IDLE,
        TR_WRITE_REQ,
        TR_WRITE_DATA,
        TR_WRITE_RESP
    );

    signal state : tr_state_t := TR_IDLE;

    -- Performance counters
    signal cycle_cnt    : unsigned(63 downto 0) := (others => '0');
    signal dispatch_cnt : unsigned(31 downto 0) := (others => '0');
    signal wave_done_cnt: unsigned(31 downto 0) := (others => '0');
    signal stall_cnt    : unsigned(63 downto 0) := (others => '0');
    signal fence_cnt    : unsigned(31 downto 0) := (others => '0');

    -- Monotonic write pointer (byte offset, advances by 8)
    signal wptr : unsigned(31 downto 0) := (others => '0');

    -- Latched event fields
    signal lat_vmid   : std_logic_vector(3 downto 0)  := (others => '0');
    signal lat_engine : std_logic_vector(7 downto 0)  := (others => '0');
    signal lat_pc     : std_logic_vector(31 downto 0) := (others => '0');
    signal lat_opcode : std_logic_vector(7 downto 0)  := (others => '0');

    -- DMA signals (decomposed — GHDL synthesis workaround)
    signal wr_valid : std_logic := '0';
    signal wr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wr_len   : std_logic_vector(8 downto 0)  := (others => '0');
    signal wd_valid : std_logic := '0';
    signal wd_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal wd_strb  : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_last  : std_logic := '0';
    signal trace_err_r : std_logic := '0';

begin

    -- Concurrent output assignments
    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wd_valid, data => wd_data, strb => wd_strb,
                    last => wd_last);

    perf_cycles     <= std_logic_vector(cycle_cnt);
    perf_dispatches <= std_logic_vector(dispatch_cnt);
    perf_waves_done <= std_logic_vector(wave_done_cnt);
    perf_stalls     <= std_logic_vector(stall_cnt);
    perf_fences     <= std_logic_vector(fence_cnt);

    process(clk)
        variable ring_off  : unsigned(31 downto 0);
        variable wr_addr_v : unsigned(63 downto 0);
        variable packed    : std_logic_vector(63 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= TR_IDLE;
                cycle_cnt    <= (others => '0');
                dispatch_cnt <= (others => '0');
                wave_done_cnt<= (others => '0');
                stall_cnt    <= (others => '0');
                fence_cnt    <= (others => '0');
                wptr         <= (others => '0');
                lat_vmid     <= (others => '0');
                lat_engine   <= (others => '0');
                lat_pc       <= (others => '0');
                lat_opcode   <= (others => '0');
                wr_valid     <= '0';
                wr_addr      <= (others => '0');
                wr_len       <= (others => '0');
                wd_valid     <= '0';
                wd_data      <= (others => '0');
                wd_strb      <= (others => '0');
                wd_last      <= '0';
                trace_err_r  <= '0';
                busy         <= '0';
            else
                -----------------------------------------------------------
                -- Performance counters (always active)
                -----------------------------------------------------------
                if cnt_cycle = '1' then
                    cycle_cnt <= cycle_cnt + 1;
                end if;
                if cnt_dispatch = '1' then
                    dispatch_cnt <= dispatch_cnt + 1;
                end if;
                if cnt_wave_done = '1' then
                    wave_done_cnt <= wave_done_cnt + 1;
                end if;
                if cnt_stall = '1' then
                    stall_cnt <= stall_cnt + 1;
                end if;
                if cnt_fence_sig = '1' then
                    fence_cnt <= fence_cnt + 1;
                end if;

                -----------------------------------------------------------
                -- Trace ring writer FSM
                -----------------------------------------------------------
                case state is
                    -------------------------------------------------------
                    when TR_IDLE =>
                        wr_valid <= '0';
                        wd_valid <= '0';
                        busy     <= '0';

                        if evt_valid = '1' and ctrl_enable = '1' and trace_err_r = '0' then
                            lat_vmid   <= evt_vmid;
                            lat_engine <= evt_engine;
                            lat_pc     <= evt_pc;
                            lat_opcode <= evt_opcode;
                            busy       <= '1';
                            state      <= TR_WRITE_REQ;
                        end if;

                    -------------------------------------------------------
                    when TR_WRITE_REQ =>
                        ring_off   := wptr mod unsigned(ctrl_ring_size);
                        wr_addr_v  := unsigned(ctrl_ring_base) + resize(ring_off, 64);

                        wr_valid <= '1';
                        wr_addr  <= std_logic_vector(wr_addr_v);
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= TR_WRITE_DATA;
                        end if;

                    -------------------------------------------------------
                    when TR_WRITE_DATA =>
                        packed := lat_pc
                                & x"00"
                                & lat_opcode
                                & lat_engine
                                & "0000" & lat_vmid;

                        wd_valid               <= '1';
                        wd_last                <= '1';
                        wd_data(63 downto 0)   <= packed;
                        wd_data(127 downto 64) <= (others => '0');
                        wd_strb                <= x"00FF";

                        if dma_wr_resp.data_ready = '1' then
                            wd_valid <= '0';
                            state <= TR_WRITE_RESP;
                        end if;

                    -------------------------------------------------------
                    when TR_WRITE_RESP =>
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                trace_err_r <= '1';
                            end if;
                            wptr  <= wptr + 8;
                            busy  <= '0';
                            state <= TR_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
