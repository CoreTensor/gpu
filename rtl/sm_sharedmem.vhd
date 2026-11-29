-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_sharedmem.vhd
-- Standard: VHDL-2008
-- SM shared memory: 16KB per workgroup, 4096 x 32-bit words.
-- Single-cycle access for all active lanes (no bank-conflict stalling).
-- 2-state FSM: accept + process in one cycle, respond in the next.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_sharedmem is
    generic (
        NUM_LANES : positive := 16;
        MEM_SIZE  : positive := 16384  -- 16KB total
    );
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Request interface (from pipeline)
        req_valid   : in  std_logic;
        req_wen     : in  std_logic;  -- '1' for store, '0' for load
        req_addrs   : in  std_logic_vector(NUM_LANES*32-1 downto 0);  -- per-lane byte address
        req_wdata   : in  std_logic_vector(NUM_LANES*32-1 downto 0);  -- per-lane write data
        req_exec    : in  std_logic_vector(NUM_LANES-1 downto 0);     -- active lanes
        req_ready   : out std_logic;

        -- Response interface
        resp_valid  : out std_logic;
        resp_rdata  : out std_logic_vector(NUM_LANES*32-1 downto 0)   -- per-lane read data
    );
end entity sm_sharedmem;

architecture rtl of sm_sharedmem is

    ---------------------------------------------------------------------------
    -- Memory array: separate process for DP16KD BRAM inference
    ---------------------------------------------------------------------------
    constant NUM_WORDS : positive := MEM_SIZE / 4;
    type mem_t is array (0 to NUM_WORDS - 1) of std_logic_vector(31 downto 0);
    signal mem : mem_t := (others => (others => '0'));

    -- BRAM port signals
    signal bram_addr  : natural range 0 to NUM_WORDS - 1 := 0;
    signal bram_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal bram_rdata : std_logic_vector(31 downto 0);
    signal bram_wen   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- FSM: serialize lane accesses (one lane per cycle for BRAM)
    ---------------------------------------------------------------------------
    type state_t is (SM_IDLE, SM_PROCESS, SM_BRAM_WAIT, SM_CAPTURE, SM_DONE);
    signal state : state_t := SM_IDLE;

    signal lane_cnt : natural range 0 to NUM_LANES := 0;

    -- Latched inputs
    signal lat_wen   : std_logic := '0';
    signal lat_addrs : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lat_wdata : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal lat_exec  : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

    -- Accumulated per-lane read results
    signal result_data : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');

    -- Track which lane's read is pending capture
    signal capture_lane : natural range 0 to NUM_LANES := 0;
    signal capture_pend : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- BRAM process (separate for reliable DP16KD inference)
    ---------------------------------------------------------------------------
    p_bram : process(clk)
    begin
        if rising_edge(clk) then
            bram_rdata <= mem(bram_addr);
            if bram_wen = '1' then
                mem(bram_addr) <= bram_wdata;
            end if;
        end if;
    end process p_bram;

    ---------------------------------------------------------------------------
    -- FSM: one lane per cycle
    -- Writes: issue BRAM write in SM_PROCESS, advance immediately
    -- Reads: issue BRAM addr in SM_PROCESS, capture result in SM_CAPTURE
    ---------------------------------------------------------------------------
    process(clk)
        variable v_addr_bits : std_logic_vector(11 downto 0);
        variable v_wdata     : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= SM_IDLE;
                lane_cnt     <= 0;
                result_data  <= (others => '0');
                bram_wen     <= '0';
                bram_addr    <= 0;
                bram_wdata   <= (others => '0');
                lat_wen      <= '0';
                lat_addrs    <= (others => '0');
                lat_wdata    <= (others => '0');
                lat_exec     <= (others => '0');
                capture_lane <= 0;
                capture_pend <= '0';
            else
                -- Default: no BRAM write
                bram_wen <= '0';

                case state is

                    when SM_IDLE =>
                        if req_valid = '1' then
                            lat_wen   <= req_wen;
                            lat_addrs <= req_addrs;
                            lat_wdata <= req_wdata;
                            lat_exec  <= req_exec;
                            lane_cnt  <= 0;
                            result_data  <= (others => '0');
                            capture_pend <= '0';
                            state <= SM_PROCESS;
                        end if;

                    when SM_PROCESS =>
                        if lane_cnt >= NUM_LANES then
                            state <= SM_DONE;
                        else
                            if lat_exec(lane_cnt) = '1' then
                                -- Extract lane address via for-loop mux
                                v_addr_bits := (others => '0');
                                for k in 0 to NUM_LANES-1 loop
                                    if k = lane_cnt then
                                        v_addr_bits := lat_addrs(k*32+13 downto k*32+2);
                                    end if;
                                end loop;
                                bram_addr <= safe_to_int(v_addr_bits);

                                if lat_wen = '1' then
                                    -- Write: extract data, issue write, advance
                                    v_wdata := (others => '0');
                                    for k in 0 to NUM_LANES-1 loop
                                        if k = lane_cnt then
                                            v_wdata := lat_wdata(k*32+31 downto k*32);
                                        end if;
                                    end loop;
                                    bram_wdata <= v_wdata;
                                    bram_wen   <= '1';
                                    lane_cnt   <= lane_cnt + 1;
                                else
                                    -- Read: issue addr, wait two cycles for BRAM data
                                    capture_lane <= lane_cnt;
                                    capture_pend <= '1';
                                    lane_cnt     <= lane_cnt + 1;
                                    state        <= SM_BRAM_WAIT;
                                end if;
                            else
                                -- Skip inactive lane
                                lane_cnt <= lane_cnt + 1;
                            end if;
                        end if;

                    when SM_BRAM_WAIT =>
                        -- Wait one cycle for BRAM registered read
                        state <= SM_CAPTURE;

                    when SM_CAPTURE =>
                        -- Capture BRAM read result into correct lane
                        if capture_pend = '1' then
                            for k in 0 to NUM_LANES-1 loop
                                if k = capture_lane then
                                    result_data(k*32+31 downto k*32) <= bram_rdata;
                                end if;
                            end loop;
                            capture_pend <= '0';
                        end if;
                        state <= SM_PROCESS;

                    when SM_DONE =>
                        state <= SM_IDLE;

                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Output assignments
    ---------------------------------------------------------------------------
    req_ready  <= '1' when state = SM_IDLE else '0';
    resp_valid <= '1' when state = SM_DONE else '0';
    resp_rdata <= result_data;

end architecture rtl;
