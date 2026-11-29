-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- fence_unit.vhd
-- Standard: VHDL-2008
-- Fence engine: SIGNAL_FENCE writes 64-bit value to memory via DMA.
-- WAIT_FENCE polls memory via DMA read, compares >= expected, retries with timeout.
-- IRQ pulse on SIGNAL_FENCE completion.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity fence_unit is
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;

        -- Command input (from cmd_streamer or router)
        cmd_valid      : in  std_logic;
        cmd_header     : in  cmd_header_t;
        cmd_data       : in  std_logic_vector(255 downto 0);
        cmd_ready      : out std_logic;

        -- DMA write (SIGNAL_FENCE)
        dma_wr_req     : out dma_wr_req_t;
        dma_wr_data    : out dma_wr_data_t;
        dma_wr_resp    : in  dma_wr_resp_t;

        -- DMA read (WAIT_FENCE)
        dma_rd_req     : out dma_rd_req_t;
        dma_rd_resp    : in  dma_rd_resp_t;

        -- IRQ output (pulse on SIGNAL_FENCE completion)
        irq_fence      : out std_logic;

        -- Fault output (WAIT_FENCE timeout)
        fault_valid    : out std_logic;
        fault_va       : out std_logic_vector(63 downto 0);
        fault_reason   : out std_logic_vector(31 downto 0)
    );
end entity fence_unit;

architecture rtl of fence_unit is

    type fu_state_t is (
        FU_IDLE,
        FU_SIG_REQ,       -- Issue DMA write request
        FU_SIG_RESP,      -- Wait for DMA write completion
        FU_WAIT_REQ,      -- Issue DMA read request
        FU_WAIT_DATA,     -- Receive DMA read data
        FU_WAIT_CMP,      -- Compare read value with expected
        FU_WAIT_RETRY     -- Delay between polls
    );

    signal state : fu_state_t := FU_IDLE;

    -- Latched command fields
    signal fence_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal fence_value : std_logic_vector(63 downto 0) := (others => '0');
    signal timeout_max : unsigned(31 downto 0) := (others => '0');

    -- Poll state
    signal poll_count  : unsigned(31 downto 0) := (others => '0');
    signal retry_count : unsigned(2 downto 0) := (others => '0');
    signal read_val    : std_logic_vector(63 downto 0) := (others => '0');

    -- Output registers
    signal cmd_ready_r  : std_logic := '0';
    -- DMA signals (decomposed — GHDL synthesis workaround)
    signal wr_valid : std_logic := '0';
    signal wr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wr_len   : std_logic_vector(8 downto 0)  := (others => '0');
    signal wd_valid : std_logic := '0';
    signal wd_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal wd_strb  : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_last  : std_logic := '0';
    signal rr_valid : std_logic := '0';
    signal rr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal rr_len   : std_logic_vector(8 downto 0)  := (others => '0');

begin

    cmd_ready   <= cmd_ready_r;
    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wd_valid, data => wd_data, strb => wd_strb,
                    last => wd_last);
    dma_rd_req  <= (valid => rr_valid, addr => rr_addr, len => rr_len);

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= FU_IDLE;
                cmd_ready_r <= '0';
                irq_fence   <= '0';
                fault_valid <= '0';
                fault_va    <= (others => '0');
                fault_reason<= (others => '0');
                wr_valid    <= '0';
                wr_addr     <= (others => '0');
                wr_len      <= (others => '0');
                wd_valid    <= '0';
                wd_data     <= (others => '0');
                wd_strb     <= (others => '0');
                wd_last     <= '0';
                rr_valid    <= '0';
                rr_addr     <= (others => '0');
                rr_len      <= (others => '0');
                fence_addr  <= (others => '0');
                fence_value <= (others => '0');
                timeout_max <= (others => '0');
                poll_count  <= (others => '0');
                retry_count <= (others => '0');
                read_val    <= (others => '0');
            else
                -- Default: clear pulses
                irq_fence   <= '0';
                fault_valid <= '0';

                case state is
                    -----------------------------------------------------------
                    when FU_IDLE =>
                        cmd_ready_r <= '0';
                        wr_valid    <= '0';
                        wd_valid    <= '0';
                        rr_valid    <= '0';

                        if cmd_valid = '1' and cmd_ready_r = '0' then
                            fence_addr  <= cmd_data(63 downto 0);
                            fence_value <= cmd_data(127 downto 64);

                            if cmd_header.opcode = OPC_SIGNAL_FENCE then
                                state <= FU_SIG_REQ;
                            elsif cmd_header.opcode = OPC_WAIT_FENCE then
                                timeout_max <= unsigned(cmd_data(159 downto 128));
                                poll_count  <= (others => '0');
                                state <= FU_WAIT_REQ;
                            else
                                cmd_ready_r <= '1';
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- SIGNAL_FENCE: DMA write 64-bit value
                    -----------------------------------------------------------
                    when FU_SIG_REQ =>
                        wr_valid <= '1';
                        wr_addr  <= fence_addr(63 downto 4) & "0000";
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        -- Pre-load write data based on 8-byte alignment
                        wd_valid <= '1';
                        wd_last  <= '1';
                        if fence_addr(3) = '0' then
                            wd_data(63 downto 0)   <= fence_value;
                            wd_data(127 downto 64) <= (others => '0');
                            wd_strb <= x"00FF";
                        else
                            wd_data(63 downto 0)   <= (others => '0');
                            wd_data(127 downto 64) <= fence_value;
                            wd_strb <= x"FF00";
                        end if;

                        if dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= FU_SIG_RESP;
                        end if;

                    when FU_SIG_RESP =>
                        -- Deassert data valid once arbiter consumes the beat
                        if dma_wr_resp.data_ready = '1' and wd_valid = '1' then
                            wd_valid <= '0';
                        end if;
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                fault_valid  <= '1';
                                fault_va     <= fence_addr;
                                fault_reason <= FAULT_DMA_WRITE_ERROR;
                                wd_valid     <= '0';
                                cmd_ready_r  <= '1';
                                state <= FU_IDLE;
                            else
                                wd_valid    <= '0';
                                irq_fence   <= '1';
                                cmd_ready_r <= '1';
                                state <= FU_IDLE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- WAIT_FENCE: DMA read + compare + retry
                    -----------------------------------------------------------
                    when FU_WAIT_REQ =>
                        rr_valid <= '1';
                        rr_addr  <= fence_addr(63 downto 4) & "0000";
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= FU_WAIT_DATA;
                        end if;

                    when FU_WAIT_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_valid  <= '1';
                                fault_va     <= fence_addr;
                                fault_reason <= FAULT_DMA_READ_ERROR;
                                cmd_ready_r  <= '1';
                                state <= FU_IDLE;
                            else
                                if fence_addr(3) = '0' then
                                    read_val <= dma_rd_resp.data(63 downto 0);
                                else
                                    read_val <= dma_rd_resp.data(127 downto 64);
                                end if;
                                state <= FU_WAIT_CMP;
                            end if;
                        end if;

                    when FU_WAIT_CMP =>
                        if unsigned(read_val) >= unsigned(fence_value) then
                            cmd_ready_r <= '1';
                            state <= FU_IDLE;
                        elsif timeout_max /= 0 and poll_count >= timeout_max then
                            fault_valid  <= '1';
                            fault_va     <= fence_addr;
                            fault_reason <= FAULT_WATCHDOG_TIMEOUT;
                            cmd_ready_r  <= '1';
                            state <= FU_IDLE;
                        else
                            poll_count  <= poll_count + 1;
                            retry_count <= (others => '0');
                            state <= FU_WAIT_RETRY;
                        end if;

                    when FU_WAIT_RETRY =>
                        retry_count <= retry_count + 1;
                        if retry_count = 7 then
                            state <= FU_WAIT_REQ;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
