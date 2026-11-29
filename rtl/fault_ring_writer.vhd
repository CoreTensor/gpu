-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- fault_ring_writer.vhd
-- Standard: VHDL-2008
-- Fault ring buffer writer: captures GPU VM fault entries and writes them
-- to a ring buffer in memory via DMA.  Each 24-byte fault entry is written
-- as two 128-bit DMA beats (32-byte stride for alignment).
-- IRQ pulse on completion.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity fault_ring_writer is
    port (
        clk             : in  std_logic;
        rst             : in  std_logic;

        -- Fault input
        fault_valid     : in  std_logic;
        fault_entry     : in  fault_entry_t;

        -- Ring buffer configuration (PA)
        fault_ring_base : in  std_logic_vector(63 downto 0);
        fault_ring_size : in  std_logic_vector(31 downto 0);

        -- DMA write port
        dma_wr_req      : out dma_wr_req_t;
        dma_wr_data     : out dma_wr_data_t;
        dma_wr_resp     : in  dma_wr_resp_t;

        -- IRQ output (pulse on fault written)
        irq_fault       : out std_logic
    );
end entity fault_ring_writer;

architecture rtl of fault_ring_writer is

    type frw_state_t is (
        FRW_IDLE,
        FRW_WRITE_B0_REQ,
        FRW_WRITE_B0_RESP,
        FRW_WRITE_B1_REQ,
        FRW_WRITE_B1_RESP,
        FRW_DONE
    );

    signal state : frw_state_t := FRW_IDLE;

    -- Monotonic write pointer (byte offset, advances by 32)
    signal wptr : unsigned(31 downto 0) := (others => '0');

    -- Latched fault entry (decomposed — GHDL synthesis workaround)
    signal lat_reason : std_logic_vector(31 downto 0) := (others => '0');
    signal lat_va     : std_logic_vector(63 downto 0) := (others => '0');
    signal lat_vmid   : std_logic_vector(15 downto 0) := (others => '0');
    signal lat_engine : std_logic_vector(15 downto 0) := (others => '0');
    signal lat_info   : std_logic_vector(63 downto 0) := (others => '0');

    -- DMA signals (decomposed — GHDL synthesis workaround)
    signal wr_valid : std_logic := '0';
    signal wr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wr_len   : std_logic_vector(8 downto 0)  := (others => '0');
    signal wd_valid : std_logic := '0';
    signal wd_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal wd_strb  : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_last  : std_logic := '0';
    signal dma_err_r : std_logic := '0';

begin

    dma_wr_req  <= (valid => wr_valid, addr => wr_addr, len => wr_len);
    dma_wr_data <= (valid => wd_valid, data => wd_data, strb => wd_strb,
                    last => wd_last);

    process(clk)
        variable ring_off : unsigned(31 downto 0);
        variable beat0_addr : unsigned(63 downto 0);
        variable beat1_addr : unsigned(63 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state      <= FRW_IDLE;
                wptr       <= (others => '0');
                lat_reason <= (others => '0');
                lat_va     <= (others => '0');
                lat_vmid   <= (others => '0');
                lat_engine <= (others => '0');
                lat_info   <= (others => '0');
                wr_valid   <= '0';
                wr_addr    <= (others => '0');
                wr_len     <= (others => '0');
                wd_valid   <= '0';
                wd_data    <= (others => '0');
                wd_strb    <= (others => '0');
                wd_last    <= '0';
                irq_fault  <= '0';
                dma_err_r  <= '0';
            else
                -- Default: clear pulse
                irq_fault <= '0';

                case state is
                    -------------------------------------------------------
                    when FRW_IDLE =>
                        wr_valid <= '0';
                        wd_valid <= '0';

                        if fault_valid = '1' then
                            lat_reason <= fault_entry.reason;
                            lat_va     <= fault_entry.va;
                            lat_vmid   <= fault_entry.vmid;
                            lat_engine <= fault_entry.engine;
                            lat_info   <= fault_entry.info;
                            state      <= FRW_WRITE_B0_REQ;
                        end if;

                    -------------------------------------------------------
                    when FRW_WRITE_B0_REQ =>
                        ring_off   := wptr mod unsigned(fault_ring_size);
                        beat0_addr := unsigned(fault_ring_base) + resize(ring_off, 64);

                        wr_valid <= '1';
                        wr_addr  <= std_logic_vector(beat0_addr);
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        wd_valid              <= '1';
                        wd_last               <= '1';
                        wd_data(31 downto 0)  <= lat_reason;
                        wd_data(47 downto 32) <= lat_engine;
                        wd_data(63 downto 48) <= lat_vmid;
                        wd_data(127 downto 64)<= lat_va;
                        wd_strb               <= x"FFFF";

                        if dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= FRW_WRITE_B0_RESP;
                        end if;

                    -------------------------------------------------------
                    when FRW_WRITE_B0_RESP =>
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                dma_err_r <= '1';
                            end if;
                            wd_valid <= '0';
                            state <= FRW_WRITE_B1_REQ;
                        end if;

                    -------------------------------------------------------
                    when FRW_WRITE_B1_REQ =>
                        ring_off   := (wptr + 16) mod unsigned(fault_ring_size);
                        beat1_addr := unsigned(fault_ring_base) + resize(ring_off, 64);

                        wr_valid <= '1';
                        wr_addr  <= std_logic_vector(beat1_addr);
                        wr_len   <= std_logic_vector(to_unsigned(1, 9));

                        wd_valid               <= '1';
                        wd_last                <= '1';
                        wd_data(63 downto 0)   <= lat_info;
                        wd_data(127 downto 64) <= (others => '0');
                        wd_strb                <= x"00FF";

                        if dma_wr_resp.req_ready = '1' then
                            wr_valid <= '0';
                            state <= FRW_WRITE_B1_RESP;
                        end if;

                    -------------------------------------------------------
                    when FRW_WRITE_B1_RESP =>
                        if dma_wr_resp.bresp_valid = '1' then
                            if dma_wr_resp.bresp_error = '1' then
                                dma_err_r <= '1';
                            end if;
                            wd_valid <= '0';
                            state <= FRW_DONE;
                        end if;

                    -------------------------------------------------------
                    when FRW_DONE =>
                        irq_fault <= '1';
                        wptr      <= wptr + 32;
                        state     <= FRW_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
