-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- queue_manager.vhd
-- Standard: VHDL-2008
-- GPU queue context manager: 32-slot queue cache with doorbell-triggered
-- readiness and round-robin arbitration per engine class.
-- Phase 2: direct-load interface (DMA-based fetch deferred to Phase 4).
-- GHDL synthesis workaround: record array decomposed into parallel plain
-- arrays to avoid record+plain-signal corruption in a single process.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.safe_numeric_pkg.all;

entity queue_manager is
    port (
        clk              : in  std_logic;
        rst              : in  std_logic;

        -- Queue descriptor load interface (Phase 2: direct load)
        load_qid         : in  std_logic_vector(4 downto 0);
        load_desc        : in  queue_desc_t;
        load_valid       : in  std_logic;

        -- Doorbell updates (from gpu_doorbells)
        db_update        : in  std_logic_vector(GPU_TOTAL_QUEUES - 1 downto 0);
        db_seq           : in  slv32_array_t(0 to GPU_TOTAL_QUEUES - 1);

        -- Engine grant interface: GFXC
        gfxc_grant_valid : out std_logic;
        gfxc_grant_qid   : out std_logic_vector(4 downto 0);
        gfxc_grant_base  : out std_logic_vector(63 downto 0);
        gfxc_grant_size  : out std_logic_vector(31 downto 0);
        gfxc_grant_rptr  : out std_logic_vector(31 downto 0);
        gfxc_grant_wptr  : out std_logic_vector(31 downto 0);
        gfxc_accept      : in  std_logic;
        gfxc_release     : in  std_logic;
        gfxc_new_rptr    : in  std_logic_vector(31 downto 0);

        -- Engine grant interface: ASYNC_C
        async_grant_valid: out std_logic;
        async_grant_qid  : out std_logic_vector(4 downto 0);
        async_grant_base : out std_logic_vector(63 downto 0);
        async_grant_size : out std_logic_vector(31 downto 0);
        async_grant_rptr : out std_logic_vector(31 downto 0);
        async_grant_wptr : out std_logic_vector(31 downto 0);
        async_accept     : in  std_logic;
        async_release    : in  std_logic;
        async_new_rptr   : in  std_logic_vector(31 downto 0);

        -- Engine grant interface: COPY
        copy_grant_valid : out std_logic;
        copy_grant_qid   : out std_logic_vector(4 downto 0);
        copy_grant_base  : out std_logic_vector(63 downto 0);
        copy_grant_size  : out std_logic_vector(31 downto 0);
        copy_grant_rptr  : out std_logic_vector(31 downto 0);
        copy_grant_wptr  : out std_logic_vector(31 downto 0);
        copy_accept      : in  std_logic;
        copy_release     : in  std_logic;
        copy_new_rptr    : in  std_logic_vector(31 downto 0)
    );
end entity queue_manager;

architecture rtl of queue_manager is

    -- Decomposed queue slot arrays (GHDL synthesis workaround)
    signal sl_valid     : std_logic_vector(0 to GPU_TOTAL_QUEUES - 1)
                          := (others => '0');
    signal sl_busy      : std_logic_vector(0 to GPU_TOTAL_QUEUES - 1)
                          := (others => '0');

    type slv64_arr_t is array (0 to GPU_TOTAL_QUEUES - 1)
                         of std_logic_vector(63 downto 0);
    type slv32_arr_t is array (0 to GPU_TOTAL_QUEUES - 1)
                         of std_logic_vector(31 downto 0);

    signal sl_ring_base : slv64_arr_t := (others => (others => '0'));
    signal sl_ring_size : slv32_arr_t := (others => (others => '0'));
    signal sl_q_flags   : slv32_arr_t := (others => (others => '0'));
    signal sl_rptr      : slv32_arr_t := (others => (others => '0'));
    signal sl_wptr      : slv32_arr_t := (others => (others => '0'));

    -- Round-robin pointers per engine class
    signal rr_gfxc  : unsigned(4 downto 0) := (others => '0');
    signal rr_async : unsigned(4 downto 0) := (others => '0');
    signal rr_copy  : unsigned(4 downto 0) := (others => '0');

    -- Grant state per engine
    signal gfxc_granted_qid  : unsigned(4 downto 0) := (others => '0');
    signal async_granted_qid : unsigned(4 downto 0) := (others => '0');
    signal copy_granted_qid  : unsigned(4 downto 0) := (others => '0');

    signal gfxc_grant_r  : std_logic := '0';
    signal async_grant_r : std_logic := '0';
    signal copy_grant_r  : std_logic := '0';

begin

    -- GFXC grant outputs
    gfxc_grant_valid <= gfxc_grant_r;
    gfxc_grant_qid   <= std_logic_vector(gfxc_granted_qid);
    gfxc_grant_base  <= sl_ring_base(safe_to_nat(gfxc_granted_qid));
    gfxc_grant_size  <= sl_ring_size(safe_to_nat(gfxc_granted_qid));
    gfxc_grant_rptr  <= sl_rptr(safe_to_nat(gfxc_granted_qid));
    gfxc_grant_wptr  <= sl_wptr(safe_to_nat(gfxc_granted_qid));

    -- ASYNC_C grant outputs
    async_grant_valid <= async_grant_r;
    async_grant_qid  <= std_logic_vector(async_granted_qid);
    async_grant_base <= sl_ring_base(safe_to_nat(async_granted_qid));
    async_grant_size <= sl_ring_size(safe_to_nat(async_granted_qid));
    async_grant_rptr <= sl_rptr(safe_to_nat(async_granted_qid));
    async_grant_wptr <= sl_wptr(safe_to_nat(async_granted_qid));

    -- COPY grant outputs
    copy_grant_valid <= copy_grant_r;
    copy_grant_qid   <= std_logic_vector(copy_granted_qid);
    copy_grant_base  <= sl_ring_base(safe_to_nat(copy_granted_qid));
    copy_grant_size  <= sl_ring_size(safe_to_nat(copy_granted_qid));
    copy_grant_rptr  <= sl_rptr(safe_to_nat(copy_granted_qid));
    copy_grant_wptr  <= sl_wptr(safe_to_nat(copy_granted_qid));

    process(clk)
        variable qid_v   : natural;
        variable check_v : unsigned(4 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                sl_valid    <= (others => '0');
                sl_busy     <= (others => '0');
                sl_ring_base <= (others => (others => '0'));
                sl_ring_size <= (others => (others => '0'));
                sl_q_flags   <= (others => (others => '0'));
                sl_rptr      <= (others => (others => '0'));
                sl_wptr      <= (others => (others => '0'));
                rr_gfxc     <= (others => '0');
                rr_async    <= (others => '0');
                rr_copy     <= (others => '0');
                gfxc_grant_r  <= '0';
                async_grant_r <= '0';
                copy_grant_r  <= '0';
                gfxc_granted_qid  <= (others => '0');
                async_granted_qid <= (others => '0');
                copy_granted_qid  <= (others => '0');
            else
                -------------------------------------------------------
                -- Queue descriptor load
                -------------------------------------------------------
                if load_valid = '1' then
                    qid_v := safe_to_nat(unsigned(load_qid));
                    if qid_v < GPU_TOTAL_QUEUES then
                        sl_valid(qid_v)     <= '1';
                        sl_ring_base(qid_v) <= load_desc.ring_base;
                        sl_ring_size(qid_v) <= load_desc.ring_size;
                        sl_q_flags(qid_v)   <= load_desc.q_flags;
                        sl_rptr(qid_v)      <= load_desc.rptr;
                        sl_wptr(qid_v)      <= load_desc.wptr;
                    end if;
                end if;

                -------------------------------------------------------
                -- Doorbell updates: update wptr
                -------------------------------------------------------
                for i in 0 to GPU_TOTAL_QUEUES - 1 loop
                    if db_update(i) = '1' and sl_valid(i) = '1' then
                        sl_wptr(i) <= db_seq(i);
                    end if;
                end loop;

                -------------------------------------------------------
                -- GFXC engine grant / release
                -------------------------------------------------------
                if gfxc_accept = '1' and gfxc_grant_r = '1' then
                    sl_busy(safe_to_nat(gfxc_granted_qid)) <= '1';
                    gfxc_grant_r <= '0';
                end if;

                if gfxc_release = '1' then
                    qid_v := safe_to_nat(gfxc_granted_qid);
                    sl_busy(qid_v) <= '0';
                    sl_rptr(qid_v) <= gfxc_new_rptr;
                end if;

                -- Find next GFXC queue (round-robin)
                if gfxc_grant_r = '0' then
                    for i in 0 to GPU_TOTAL_QUEUES - 1 loop
                        check_v := rr_gfxc + to_unsigned(i, 5);
                        if check_v >= GPU_TOTAL_QUEUES then
                            check_v := check_v - GPU_TOTAL_QUEUES;
                        end if;
                        qid_v := safe_to_nat(check_v);
                        if sl_valid(qid_v) = '1' and
                           sl_busy(qid_v) = '0' and
                           sl_q_flags(qid_v)(Q_FLAG_ENABLE) = '1' and
                           sl_rptr(qid_v) /= sl_wptr(qid_v) and
                           sl_q_flags(qid_v)(Q_FLAG_CLASS_GFXC) = '1' then
                            gfxc_granted_qid <= check_v;
                            gfxc_grant_r <= '1';
                            if check_v >= GPU_TOTAL_QUEUES - 1 then
                                rr_gfxc <= (others => '0');
                            else
                                rr_gfxc <= check_v + 1;
                            end if;
                            exit;
                        end if;
                    end loop;
                end if;

                -------------------------------------------------------
                -- ASYNC_C engine grant / release
                -------------------------------------------------------
                if async_accept = '1' and async_grant_r = '1' then
                    sl_busy(safe_to_nat(async_granted_qid)) <= '1';
                    async_grant_r <= '0';
                end if;

                if async_release = '1' then
                    qid_v := safe_to_nat(async_granted_qid);
                    sl_busy(qid_v) <= '0';
                    sl_rptr(qid_v) <= async_new_rptr;
                end if;

                if async_grant_r = '0' then
                    for i in 0 to GPU_TOTAL_QUEUES - 1 loop
                        check_v := rr_async + to_unsigned(i, 5);
                        if check_v >= GPU_TOTAL_QUEUES then
                            check_v := check_v - GPU_TOTAL_QUEUES;
                        end if;
                        qid_v := safe_to_nat(check_v);
                        if sl_valid(qid_v) = '1' and
                           sl_busy(qid_v) = '0' and
                           sl_q_flags(qid_v)(Q_FLAG_ENABLE) = '1' and
                           sl_rptr(qid_v) /= sl_wptr(qid_v) and
                           sl_q_flags(qid_v)(Q_FLAG_CLASS_ASY) = '1' then
                            async_granted_qid <= check_v;
                            async_grant_r <= '1';
                            if check_v >= GPU_TOTAL_QUEUES - 1 then
                                rr_async <= (others => '0');
                            else
                                rr_async <= check_v + 1;
                            end if;
                            exit;
                        end if;
                    end loop;
                end if;

                -------------------------------------------------------
                -- COPY engine grant / release
                -------------------------------------------------------
                if copy_accept = '1' and copy_grant_r = '1' then
                    sl_busy(safe_to_nat(copy_granted_qid)) <= '1';
                    copy_grant_r <= '0';
                end if;

                if copy_release = '1' then
                    qid_v := safe_to_nat(copy_granted_qid);
                    sl_busy(qid_v) <= '0';
                    sl_rptr(qid_v) <= copy_new_rptr;
                end if;

                if copy_grant_r = '0' then
                    for i in 0 to GPU_TOTAL_QUEUES - 1 loop
                        check_v := rr_copy + to_unsigned(i, 5);
                        if check_v >= GPU_TOTAL_QUEUES then
                            check_v := check_v - GPU_TOTAL_QUEUES;
                        end if;
                        qid_v := safe_to_nat(check_v);
                        if sl_valid(qid_v) = '1' and
                           sl_busy(qid_v) = '0' and
                           sl_q_flags(qid_v)(Q_FLAG_ENABLE) = '1' and
                           sl_rptr(qid_v) /= sl_wptr(qid_v) and
                           sl_q_flags(qid_v)(Q_FLAG_CLASS_COPY) = '1' then
                            copy_granted_qid <= check_v;
                            copy_grant_r <= '1';
                            if check_v >= GPU_TOTAL_QUEUES - 1 then
                                rr_copy <= (others => '0');
                            else
                                rr_copy <= check_v + 1;
                            end if;
                            exit;
                        end if;
                    end loop;
                end if;

            end if;
        end if;
    end process;

end architecture rtl;
