-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- compute_frontend.vhd
-- Standard: VHDL-2008
-- Compute frontend: accepts DISPATCH commands, DMA-fetches kernel object header
-- (32 bytes, 2 beats of 16 bytes), validates it, then generates workgroup
-- descriptors for SM clusters.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity compute_frontend is
    generic (
        G_LANES      : positive := GPU_LANES;
        G_MAX_REGS   : positive := GPU_MAX_REGS;
        G_SHARED_MEM : positive := GPU_SHARED_MEM_SIZE
    );
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;

        -- Command input (from cmd_streamer)
        cmd_valid      : in  std_logic;
        cmd_header     : in  cmd_header_t;
        cmd_data       : in  std_logic_vector(255 downto 0);
        cmd_ready      : out std_logic;

        -- DMA read (to fetch kernel header)
        dma_rd_req     : out dma_rd_req_t;
        dma_rd_resp    : in  dma_rd_resp_t;

        -- Workgroup output (to SM dispatcher)
        wg_valid       : out std_logic;
        wg_desc        : out workgroup_desc_t;
        wg_ready       : in  std_logic;

        -- Fault output
        fault_valid    : out std_logic;
        fault_reason   : out std_logic_vector(31 downto 0);

        -- Status
        busy           : out std_logic
    );
end entity compute_frontend;

architecture rtl of compute_frontend is

    type cf_state_t is (
        CF_IDLE,
        CF_FETCH_HDR0_REQ,
        CF_FETCH_HDR0_DATA,
        CF_FETCH_HDR1_REQ,
        CF_FETCH_HDR1_DATA,
        CF_VALIDATE,
        CF_DIV_X,           -- sequential divide: ceil(grid_x / group_x)
        CF_DIV_Y,           -- sequential divide: ceil(grid_y / group_y)
        CF_DIV_Z,           -- sequential divide: ceil(grid_z / group_z)
        CF_GEN_WG,
        CF_DONE,
        CF_FAULT
    );

    signal state : cf_state_t := CF_IDLE;

    -- Latched dispatch fields
    signal kernel_addr : std_logic_vector(63 downto 0)  := (others => '0');
    signal param_addr  : std_logic_vector(63 downto 0)  := (others => '0');
    signal desc_root   : std_logic_vector(31 downto 0)  := (others => '0');
    signal grid_x      : unsigned(15 downto 0)          := (others => '0');
    signal grid_y      : unsigned(15 downto 0)          := (others => '0');
    signal grid_z      : unsigned(15 downto 0)          := (others => '0');
    signal group_x     : unsigned(15 downto 0)          := (others => '0');
    signal group_y     : unsigned(15 downto 0)          := (others => '0');
    signal group_z     : unsigned(15 downto 0)          := (others => '0');

    -- DMA-fetched kernel object header (32 bytes = 256 bits)
    signal kobj_bytes  : std_logic_vector(255 downto 0) := (others => '0');

    -- Parsed kernel header fields — individual signals (GHDL workaround)
    signal kh_magic        : std_logic_vector(31 downto 0) := (others => '0');
    signal kh_isa_ver      : std_logic_vector(15 downto 0) := (others => '0');
    signal kh_flags        : std_logic_vector(15 downto 0) := (others => '0');
    signal kh_code_size    : std_logic_vector(31 downto 0) := (others => '0');
    signal kh_const_size   : std_logic_vector(31 downto 0) := (others => '0');
    signal kh_max_regs     : std_logic_vector(31 downto 0) := (others => '0');
    signal kh_shared_bytes : std_logic_vector(31 downto 0) := (others => '0');
    signal kh_entry_pc     : std_logic_vector(31 downto 0) := (others => '0');

    -- Workgroup iteration counters
    signal wg_id_x     : unsigned(15 downto 0) := (others => '0');
    signal wg_id_y     : unsigned(15 downto 0) := (others => '0');
    signal wg_id_z     : unsigned(15 downto 0) := (others => '0');

    -- Precomputed grid workgroup counts (avoids 16-bit overflow in iteration)
    signal grid_wg_x   : unsigned(15 downto 0) := (others => '0');
    signal grid_wg_y   : unsigned(15 downto 0) := (others => '0');
    signal grid_wg_z   : unsigned(15 downto 0) := (others => '0');

    -- Computed num_waves
    signal num_waves   : unsigned(3 downto 0) := (others => '0');

    -- Sequential divider (ceil(dividend / divisor), 16-bit)
    -- Uses non-restoring algorithm, completes in 16 cycles
    signal div_dividend : unsigned(15 downto 0) := (others => '0');
    signal div_divisor  : unsigned(15 downto 0) := (others => '0');
    signal div_quotient : unsigned(15 downto 0) := (others => '0');
    signal div_remain   : unsigned(16 downto 0) := (others => '0');
    signal div_step     : natural range 0 to 16 := 0;
    signal div_done     : std_logic := '0';

    -- Lanes shift amount (compile-time constant for power-of-2 G_LANES)
    function clog2(n : positive) return natural is
        variable v : positive := 1;
        variable r : natural := 0;
    begin
        while v < n loop
            v := v * 2;
            r := r + 1;
        end loop;
        return r;
    end function;

    constant LANES_SHIFT : natural := clog2(G_LANES);

    -- Output registers
    signal cmd_ready_r : std_logic := '0';
    signal wg_valid_r  : std_logic := '0';

    -- Workgroup descriptor — individual signals (GHDL synthesis workaround:
    -- driving records + plain signals from one process corrupts outputs)
    signal wd_wg_id_x      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_wg_id_y      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_wg_id_z      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_kernel_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal wd_param_addr   : std_logic_vector(63 downto 0) := (others => '0');
    signal wd_desc_root    : std_logic_vector(31 downto 0) := (others => '0');
    signal wd_group_x      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_group_y      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_group_z      : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_max_regs     : std_logic_vector(5 downto 0)  := (others => '0');
    signal wd_shared_bytes : std_logic_vector(15 downto 0) := (others => '0');
    signal wd_entry_pc     : std_logic_vector(31 downto 0) := (others => '0');
    signal wd_num_waves    : std_logic_vector(3 downto 0)  := (others => '0');

    -- DMA read request — individual signals (GHDL synthesis workaround:
    -- driving records + plain signals from one process corrupts outputs)
    signal rr_valid : std_logic := '0';
    signal rr_addr  : std_logic_vector(63 downto 0) := (others => '0');
    signal rr_len   : std_logic_vector(8 downto 0) := (others => '0');

begin

    cmd_ready  <= cmd_ready_r;
    wg_valid   <= wg_valid_r;

    -- DMA read request record aggregation (GHDL workaround)
    dma_rd_req <= (valid => rr_valid, addr => rr_addr, len => rr_len);

    -- Workgroup descriptor record aggregation (GHDL workaround)
    wg_desc <= (wg_id_x      => wd_wg_id_x,
                wg_id_y      => wd_wg_id_y,
                wg_id_z      => wd_wg_id_z,
                kernel_addr  => wd_kernel_addr,
                param_addr   => wd_param_addr,
                desc_root    => wd_desc_root,
                group_x      => wd_group_x,
                group_y      => wd_group_y,
                group_z      => wd_group_z,
                max_regs     => wd_max_regs,
                shared_bytes => wd_shared_bytes,
                entry_pc     => wd_entry_pc,
                num_waves    => wd_num_waves,
                shader_type  => (others => '0'));

    process(clk)
        variable total_threads : unsigned(31 downto 0);
        variable waves_v       : unsigned(31 downto 0);
        variable v_remain      : unsigned(16 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= CF_IDLE;
                cmd_ready_r  <= '0';
                rr_valid     <= '0';
                rr_addr      <= (others => '0');
                rr_len       <= (others => '0');
                wg_valid_r      <= '0';
                wd_wg_id_x      <= (others => '0');
                wd_wg_id_y      <= (others => '0');
                wd_wg_id_z      <= (others => '0');
                wd_kernel_addr  <= (others => '0');
                wd_param_addr   <= (others => '0');
                wd_desc_root    <= (others => '0');
                wd_group_x      <= (others => '0');
                wd_group_y      <= (others => '0');
                wd_group_z      <= (others => '0');
                wd_max_regs     <= (others => '0');
                wd_shared_bytes <= (others => '0');
                wd_entry_pc     <= (others => '0');
                wd_num_waves    <= (others => '0');
                fault_valid  <= '0';
                fault_reason <= (others => '0');
                busy         <= '0';
                kernel_addr  <= (others => '0');
                param_addr   <= (others => '0');
                desc_root    <= (others => '0');
                grid_x       <= (others => '0');
                grid_y       <= (others => '0');
                grid_z       <= (others => '0');
                group_x      <= (others => '0');
                group_y      <= (others => '0');
                group_z      <= (others => '0');
                kobj_bytes      <= (others => '0');
                kh_magic        <= (others => '0');
                kh_isa_ver      <= (others => '0');
                kh_flags        <= (others => '0');
                kh_code_size    <= (others => '0');
                kh_const_size   <= (others => '0');
                kh_max_regs     <= (others => '0');
                kh_shared_bytes <= (others => '0');
                kh_entry_pc     <= (others => '0');
                wg_id_x      <= (others => '0');
                wg_id_y      <= (others => '0');
                wg_id_z      <= (others => '0');
                grid_wg_x    <= (others => '0');
                grid_wg_y    <= (others => '0');
                grid_wg_z    <= (others => '0');
                num_waves    <= (others => '0');
            else
                -- Default: clear pulses
                fault_valid <= '0';

                case state is
                    -----------------------------------------------------------
                    when CF_IDLE =>
                        cmd_ready_r <= '0';
                        rr_valid    <= '0';
                        wg_valid_r  <= '0';
                        busy        <= '0';

                        if cmd_valid = '1' and cmd_ready_r = '0' then
                            if cmd_header.opcode = OPC_DISPATCH then
                                -- Latch dispatch fields
                                kernel_addr <= cmd_data(63 downto 0);
                                param_addr  <= cmd_data(127 downto 64);
                                desc_root   <= cmd_data(159 downto 128);
                                grid_x      <= unsigned(cmd_data(175 downto 160));
                                grid_y      <= unsigned(cmd_data(191 downto 176));
                                grid_z      <= unsigned(cmd_data(207 downto 192));
                                group_x     <= unsigned(cmd_data(223 downto 208));
                                group_y     <= unsigned(cmd_data(239 downto 224));
                                group_z     <= unsigned(cmd_data(255 downto 240));
                                busy        <= '1';
                                state       <= CF_FETCH_HDR0_REQ;
                            else
                                -- Not DISPATCH: pass through immediately
                                cmd_ready_r <= '1';
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Fetch kernel header beat 0 (bytes 0-15)
                    -----------------------------------------------------------
                    when CF_FETCH_HDR0_REQ =>
                        rr_valid <= '1';
                        rr_addr  <= kernel_addr;
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= CF_FETCH_HDR0_DATA;
                        end if;

                    when CF_FETCH_HDR0_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_valid  <= '1';
                                fault_reason <= FAULT_DMA_READ_ERROR;
                                state        <= CF_FAULT;
                            else
                                -- Store bytes 0-15 (128 bits)
                                kobj_bytes(127 downto 0) <= dma_rd_resp.data;
                                state <= CF_FETCH_HDR1_REQ;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Fetch kernel header beat 1 (bytes 16-31)
                    -----------------------------------------------------------
                    when CF_FETCH_HDR1_REQ =>
                        rr_valid <= '1';
                        rr_addr  <= std_logic_vector(
                            unsigned(kernel_addr) + to_unsigned(16, 64));
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));

                        if dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= CF_FETCH_HDR1_DATA;
                        end if;

                    when CF_FETCH_HDR1_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_valid  <= '1';
                                fault_reason <= FAULT_DMA_READ_ERROR;
                                state        <= CF_FAULT;
                            else
                                -- Store bytes 16-31 (128 bits)
                                kobj_bytes(255 downto 128) <= dma_rd_resp.data;
                                state <= CF_VALIDATE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Validate kernel header
                    -----------------------------------------------------------
                    when CF_VALIDATE =>
                        -- Parse kernel_obj_header_t from the 32 fetched bytes (LE)
                        -- magic       = bytes[3:0]   = bits[31:0]
                        -- isa_ver     = bytes[5:4]   = bits[47:32]
                        -- flags       = bytes[7:6]   = bits[63:48]
                        -- code_size   = bytes[11:8]  = bits[95:64]
                        -- const_size  = bytes[15:12] = bits[127:96]
                        -- max_regs    = bytes[19:16] = bits[159:128]
                        -- shared_bytes= bytes[23:20] = bits[191:160]
                        -- entry_pc    = bytes[27:24] = bits[223:192]
                        kh_magic        <= kobj_bytes(31 downto 0);
                        kh_isa_ver      <= kobj_bytes(47 downto 32);
                        kh_flags        <= kobj_bytes(63 downto 48);
                        kh_code_size    <= kobj_bytes(95 downto 64);
                        kh_const_size   <= kobj_bytes(127 downto 96);
                        kh_max_regs     <= kobj_bytes(159 downto 128);
                        kh_shared_bytes <= kobj_bytes(191 downto 160);
                        kh_entry_pc     <= kobj_bytes(223 downto 192);

                        -- Validation checks
                        if kobj_bytes(31 downto 0) /= KOBJ_MAGIC then
                            -- Bad magic
                            fault_valid  <= '1';
                            fault_reason <= FAULT_KERNEL_VALIDATION;
                            state        <= CF_FAULT;
                        elsif kobj_bytes(47 downto 32) /= KOBJ_ISA_VER then
                            -- Bad ISA version
                            fault_valid  <= '1';
                            fault_reason <= FAULT_KERNEL_VALIDATION;
                            state        <= CF_FAULT;
                        elsif unsigned(kobj_bytes(159 downto 128)) > to_unsigned(G_MAX_REGS, 32) then
                            -- max_regs exceeds limit
                            fault_valid  <= '1';
                            fault_reason <= FAULT_KERNEL_VALIDATION;
                            state        <= CF_FAULT;
                        elsif unsigned(kobj_bytes(191 downto 160)) > to_unsigned(G_SHARED_MEM, 32) then
                            -- shared_bytes exceeds limit
                            fault_valid  <= '1';
                            fault_reason <= FAULT_KERNEL_VALIDATION;
                            state        <= CF_FAULT;
                        elsif unsigned(kobj_bytes(95 downto 64)) > to_unsigned(GPU_MAX_CODE_SIZE, 32) then
                            -- code_size exceeds limit
                            fault_valid  <= '1';
                            fault_reason <= FAULT_KERNEL_VALIDATION;
                            state        <= CF_FAULT;
                        else
                            -- Validation passed: compute num_waves via shift
                            -- (G_LANES is power-of-2, so / G_LANES = >> LANES_SHIFT)
                            total_threads := resize(
                                resize(
                                    resize(group_x, 32) * resize(group_y, 32),
                                    32) * resize(group_z, 32),
                                32);
                            waves_v := shift_right(
                                total_threads + to_unsigned(G_LANES - 1, 32),
                                LANES_SHIFT);
                            -- Cap at 4-bit max (15)
                            if waves_v > 15 then
                                num_waves <= x"F";
                            else
                                num_waves <= resize(waves_v, 4);
                            end if;

                            wg_id_x <= (others => '0');
                            wg_id_y <= (others => '0');
                            wg_id_z <= (others => '0');

                            -- Start sequential divide: ceil(grid_x / group_x)
                            div_dividend <= grid_x + group_x - 1;
                            div_divisor  <= group_x;
                            div_step     <= 0;
                            div_done     <= '0';
                            div_remain   <= (others => '0');
                            div_quotient <= (others => '0');
                            state        <= CF_DIV_X;
                        end if;

                    -----------------------------------------------------------
                    -- Sequential divides: ceil(grid / group) for X, Y, Z
                    -- Restoring division: 16 cycles per divide
                    -----------------------------------------------------------
                    when CF_DIV_X | CF_DIV_Y | CF_DIV_Z =>
                        if div_done = '0' then
                            -- One step of restoring division
                            v_remain := shift_left(div_remain, 1);
                            v_remain(0) := div_dividend(15 - div_step);
                            if v_remain >= resize(div_divisor, 17) then
                                div_remain <= v_remain - resize(div_divisor, 17);
                                div_quotient(15 - div_step) <= '1';
                            else
                                div_remain <= v_remain;
                            end if;
                            if div_step = 15 then
                                div_done <= '1';
                            else
                                div_step <= div_step + 1;
                            end if;
                        else
                            -- Division complete — latch result, start next
                            div_done <= '0';
                            case state is
                                when CF_DIV_X =>
                                    grid_wg_x    <= div_quotient;
                                    div_dividend <= grid_y + group_y - 1;
                                    div_divisor  <= group_y;
                                    div_step     <= 0;
                                    div_remain   <= (others => '0');
                                    div_quotient <= (others => '0');
                                    state        <= CF_DIV_Y;
                                when CF_DIV_Y =>
                                    grid_wg_y    <= div_quotient;
                                    div_dividend <= grid_z + group_z - 1;
                                    div_divisor  <= group_z;
                                    div_step     <= 0;
                                    div_remain   <= (others => '0');
                                    div_quotient <= (others => '0');
                                    state        <= CF_DIV_Z;
                                when CF_DIV_Z =>
                                    grid_wg_z    <= div_quotient;
                                    state        <= CF_GEN_WG;
                                when others =>
                                    null;
                            end case;
                        end if;

                    -----------------------------------------------------------
                    -- Generate workgroup descriptors
                    -----------------------------------------------------------
                    when CF_GEN_WG =>
                        -- Present current workgroup descriptor
                        wg_valid_r      <= '1';
                        wd_wg_id_x      <= std_logic_vector(wg_id_x);
                        wd_wg_id_y      <= std_logic_vector(wg_id_y);
                        wd_wg_id_z      <= std_logic_vector(wg_id_z);
                        wd_kernel_addr  <= kernel_addr;
                        wd_param_addr   <= param_addr;
                        wd_desc_root    <= desc_root;
                        wd_group_x      <= std_logic_vector(group_x);
                        wd_group_y      <= std_logic_vector(group_y);
                        wd_group_z      <= std_logic_vector(group_z);
                        wd_max_regs     <= kh_max_regs(5 downto 0);
                        wd_shared_bytes <= kh_shared_bytes(15 downto 0);
                        wd_entry_pc     <= kh_entry_pc;
                        wd_num_waves    <= std_logic_vector(num_waves);

                        -- Wait for handshake (registered valid pattern)
                        if wg_valid_r = '1' and wg_ready = '1' then
                            wg_valid_r <= '0';

                            -- Advance to next workgroup (x innermost)
                            -- Uses precomputed grid_wg_* to avoid overflow
                            if wg_id_x + 1 < grid_wg_x then
                                wg_id_x <= wg_id_x + 1;
                            else
                                wg_id_x <= (others => '0');
                                if wg_id_y + 1 < grid_wg_y then
                                    wg_id_y <= wg_id_y + 1;
                                else
                                    wg_id_y <= (others => '0');
                                    if wg_id_z + 1 < grid_wg_z then
                                        wg_id_z <= wg_id_z + 1;
                                    else
                                        -- All workgroups generated
                                        state <= CF_DONE;
                                    end if;
                                end if;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Completion: signal cmd_ready for one cycle
                    -----------------------------------------------------------
                    when CF_DONE =>
                        cmd_ready_r <= '1';
                        state       <= CF_IDLE;

                    -----------------------------------------------------------
                    -- Fault: stay until next reset (already pulsed fault_valid)
                    -----------------------------------------------------------
                    when CF_FAULT =>
                        cmd_ready_r <= '1';
                        state       <= CF_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
