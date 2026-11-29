-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- bar0_mmio.vhd
-- Standard: VHDL-2008
-- GPU BAR0 MMIO register interface (AXI4-Lite slave)
-- Register map: DESIGN.md section 4 (BAR0 registers)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.axi4lite_pkg.all;

entity bar0_mmio is
    port (
        clk             : in  std_logic;
        rst             : in  std_logic;

        -- AXI4-Lite slave interface
        s_axi_in        : in  axi4lite_slave_in_t;
        s_axi_out       : out axi4lite_slave_out_t;

        -- Register outputs
        ctx_table_base  : out std_logic_vector(63 downto 0);
        ctx_table_size  : out std_logic_vector(31 downto 0);
        intr_enable     : out std_logic_vector(31 downto 0);

        -- Register inputs
        intr_status_in  : in  std_logic_vector(31 downto 0);

        -- TLB invalidate pulse
        tlb_inv_pulse   : out std_logic;

        -- Interrupt status write-1-clear
        intr_clear      : out std_logic_vector(31 downto 0);

        -- Scanout configuration outputs
        scanout_enable  : out std_logic;
        scanout_fb_base : out std_logic_vector(63 downto 0);
        scanout_fb_stride : out std_logic_vector(31 downto 0);
        scanout_h_active  : out std_logic_vector(15 downto 0);
        scanout_h_fp      : out std_logic_vector(15 downto 0);
        scanout_h_sync    : out std_logic_vector(15 downto 0);
        scanout_h_bp      : out std_logic_vector(15 downto 0);
        scanout_v_active  : out std_logic_vector(15 downto 0);
        scanout_v_fp      : out std_logic_vector(15 downto 0);
        scanout_v_sync    : out std_logic_vector(15 downto 0);
        scanout_v_bp      : out std_logic_vector(15 downto 0);

        -- GFX perf counter inputs (read-only)
        gfx_perf_tris     : in  std_logic_vector(31 downto 0);
        gfx_perf_frags    : in  std_logic_vector(31 downto 0);
        gfx_perf_pix      : in  std_logic_vector(31 downto 0);
        gfx_status        : in  std_logic_vector(31 downto 0)
    );
end entity bar0_mmio;

architecture rtl of bar0_mmio is

    -- Registers
    signal reg_ctx_base_lo : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_ctx_base_hi : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_ctx_size    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_intr_status : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_intr_enable : std_logic_vector(31 downto 0) := (others => '0');

    -- Scanout registers
    signal reg_scanout_ctrl  : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_fb_base_lo    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_fb_base_hi    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_fb_stride     : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_h_active      : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_h_timing      : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_v_active      : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_v_timing      : std_logic_vector(31 downto 0) := (others => '0');

    -- AXI4-Lite handshake state
    signal aw_done    : std_logic := '0';
    signal w_done     : std_logic := '0';
    signal aw_addr    : std_logic_vector(15 downto 0) := (others => '0');
    signal wr_data_lat: std_logic_vector(31 downto 0) := (others => '0');
    signal ar_active  : std_logic := '0';

    -- Output signals (decomposed — GHDL synthesis workaround)
    signal so_awready : std_logic := '0';
    signal so_wready  : std_logic := '0';
    signal so_bresp   : std_logic_vector(1 downto 0)  := (others => '0');
    signal so_bvalid  : std_logic := '0';
    signal so_arready : std_logic := '0';
    signal so_rdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal so_rresp   : std_logic_vector(1 downto 0)  := (others => '0');
    signal so_rvalid  : std_logic := '0';

begin

    s_axi_out  <= (awready => so_awready, wready => so_wready,
                   bresp => so_bresp, bvalid => so_bvalid,
                   arready => so_arready, rdata => so_rdata,
                   rresp => so_rresp, rvalid => so_rvalid);
    ctx_table_base <= reg_ctx_base_hi & reg_ctx_base_lo;
    ctx_table_size <= reg_ctx_size;
    intr_enable    <= reg_intr_enable;

    -- Scanout config outputs
    scanout_enable    <= reg_scanout_ctrl(0);
    scanout_fb_base   <= reg_fb_base_hi & reg_fb_base_lo;
    scanout_fb_stride <= reg_fb_stride;
    scanout_h_active  <= reg_h_active(15 downto 0);
    scanout_h_fp      <= reg_h_timing(15 downto 0);
    scanout_h_sync    <= reg_h_timing(31 downto 16);
    scanout_h_bp      <= reg_h_active(31 downto 16);
    scanout_v_active  <= reg_v_active(15 downto 0);
    scanout_v_fp      <= reg_v_timing(15 downto 0);
    scanout_v_sync    <= reg_v_timing(31 downto 16);
    scanout_v_bp      <= reg_v_active(31 downto 16);

    process(clk)
        variable addr_v : natural;
        variable rdata  : std_logic_vector(31 downto 0);
        variable w1c    : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                reg_ctx_base_lo <= (others => '0');
                reg_ctx_base_hi <= (others => '0');
                reg_ctx_size    <= (others => '0');
                reg_intr_status <= (others => '0');
                reg_intr_enable <= (others => '0');
                aw_done         <= '0';
                w_done          <= '0';
                aw_addr         <= (others => '0');
                wr_data_lat     <= (others => '0');
                ar_active       <= '0';
                so_awready      <= '0';
                so_wready       <= '0';
                so_bresp        <= (others => '0');
                so_bvalid       <= '0';
                so_arready      <= '0';
                so_rdata        <= (others => '0');
                so_rresp        <= (others => '0');
                so_rvalid       <= '0';
                tlb_inv_pulse   <= '0';
                intr_clear      <= (others => '0');
                reg_scanout_ctrl <= (others => '0');
                reg_fb_base_lo   <= (others => '0');
                reg_fb_base_hi   <= (others => '0');
                reg_fb_stride    <= (others => '0');
                reg_h_active     <= (others => '0');
                reg_h_timing     <= (others => '0');
                reg_v_active     <= (others => '0');
                reg_v_timing     <= (others => '0');
            else
                -- Default pulse signals
                tlb_inv_pulse <= '0';
                intr_clear    <= (others => '0');

                -- Latch external interrupt status
                reg_intr_status <= reg_intr_status or intr_status_in;

                ---------------------------------------------------------------
                -- Write address channel
                ---------------------------------------------------------------
                if s_axi_in.awvalid = '1' and aw_done = '0' and so_bvalid = '0' then
                    so_awready <= '1';
                    aw_addr <= s_axi_in.awaddr(15 downto 0);
                    aw_done <= '1';
                else
                    so_awready <= '0';
                end if;

                ---------------------------------------------------------------
                -- Write data channel
                ---------------------------------------------------------------
                if s_axi_in.wvalid = '1' and w_done = '0' and so_bvalid = '0' then
                    so_wready   <= '1';
                    w_done      <= '1';
                    wr_data_lat <= s_axi_in.wdata;
                else
                    so_wready <= '0';
                end if;

                ---------------------------------------------------------------
                -- Write execute
                ---------------------------------------------------------------
                if aw_done = '1' and w_done = '1' and so_bvalid = '0' then
                    addr_v := to_integer(unsigned(aw_addr(15 downto 2) & "00"));

                    case addr_v is
                        when 16#0010# => reg_ctx_base_lo <= wr_data_lat;
                        when 16#0014# => reg_ctx_base_hi <= wr_data_lat;
                        when 16#0018# => reg_ctx_size <= wr_data_lat;
                        when 16#0020# =>
                            w1c := reg_intr_status and (not wr_data_lat);
                            reg_intr_status <= w1c;
                            intr_clear <= wr_data_lat;
                        when 16#0024# => reg_intr_enable <= wr_data_lat;
                        when 16#0030# => tlb_inv_pulse <= '1';
                        when 16#2000# => reg_scanout_ctrl <= wr_data_lat;
                        when 16#2004# => reg_fb_base_lo <= wr_data_lat;
                        when 16#2008# => reg_fb_base_hi <= wr_data_lat;
                        when 16#200C# => reg_fb_stride <= wr_data_lat;
                        when 16#2010# => reg_h_active <= wr_data_lat;
                        when 16#2014# => reg_h_timing <= wr_data_lat;
                        when 16#2018# => reg_v_active <= wr_data_lat;
                        when 16#201C# => reg_v_timing <= wr_data_lat;
                        when others => null;
                    end case;

                    so_bresp  <= AXIL_RESP_OKAY;
                    so_bvalid <= '1';
                    aw_done <= '0';
                    w_done  <= '0';
                end if;

                -- Write response handshake
                if so_bvalid = '1' and s_axi_in.bready = '1' then
                    so_bvalid <= '0';
                end if;

                ---------------------------------------------------------------
                -- Read address channel
                ---------------------------------------------------------------
                if s_axi_in.arvalid = '1' and ar_active = '0' and so_rvalid = '0' then
                    so_arready <= '1';
                    ar_active <= '1';

                    addr_v := to_integer(unsigned(s_axi_in.araddr(15 downto 2) & "00"));
                    rdata := (others => '0');

                    case addr_v is
                        when 16#0000# => rdata := GPU_DEVICE_ID_VAL;
                        when 16#0004# => rdata := GPU_DEVICE_CAPS_VAL;
                        when 16#0010# => rdata := reg_ctx_base_lo;
                        when 16#0014# => rdata := reg_ctx_base_hi;
                        when 16#0018# => rdata := reg_ctx_size;
                        when 16#0020# => rdata := reg_intr_status;
                        when 16#0024# => rdata := reg_intr_enable;
                        when 16#0040# => rdata := gfx_status;
                        when 16#0044# => rdata := gfx_perf_tris;
                        when 16#0048# => rdata := gfx_perf_frags;
                        when 16#004C# => rdata := gfx_perf_pix;
                        when 16#2000# => rdata := reg_scanout_ctrl;
                        when 16#2004# => rdata := reg_fb_base_lo;
                        when 16#2008# => rdata := reg_fb_base_hi;
                        when 16#200C# => rdata := reg_fb_stride;
                        when 16#2010# => rdata := reg_h_active;
                        when 16#2014# => rdata := reg_h_timing;
                        when 16#2018# => rdata := reg_v_active;
                        when 16#201C# => rdata := reg_v_timing;
                        when others => rdata := (others => '0');
                    end case;

                    so_rdata  <= rdata;
                    so_rresp  <= AXIL_RESP_OKAY;
                    so_rvalid <= '1';
                else
                    so_arready <= '0';
                end if;

                -- Read data handshake
                if so_rvalid = '1' and s_axi_in.rready = '1' then
                    so_rvalid <= '0';
                    ar_active <= '0';
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
