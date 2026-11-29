-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- vm_tlb.vhd
-- Standard: VHDL-2008
-- Translation Lookaside Buffer for GPU VM subsystem.
-- Fully associative, 1-cycle lookup with registered outputs.
-- FIFO eviction policy on fill, invalidation by VMID/VA/global.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.safe_numeric_pkg.all;

entity vm_tlb is
    generic (
        NUM_ENTRIES : positive := 32
    );
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Lookup request
        req         : in  tlb_req_t;

        -- Lookup response (1-cycle latency, registered)
        resp        : out tlb_resp_t;

        -- Fill interface (from page walker)
        fill_valid  : in  std_logic;
        fill_vmid   : in  std_logic_vector(3 downto 0);
        fill_vpn    : in  std_logic_vector(35 downto 0);   -- VA[47:12]
        fill_ppn    : in  std_logic_vector(39 downto 0);   -- PA[51:12]
        fill_perms  : in  std_logic_vector(4 downto 0);    -- {global, exec, uncached, write, read}

        -- Invalidation interface
        inv_valid   : in  std_logic;
        inv_mode    : in  std_logic_vector(1 downto 0);    -- 00=by_vmid, 01=by_va, 10=global
        inv_vmid    : in  std_logic_vector(3 downto 0);
        inv_va      : in  std_logic_vector(63 downto 0)
    );
end entity vm_tlb;

architecture rtl of vm_tlb is

    ---------------------------------------------------------------------------
    -- clog2: ceiling log-base-2 (needed for pointer width)
    ---------------------------------------------------------------------------
    function clog2(val : positive) return positive is
        variable v : positive := 1;
        variable n : natural  := 0;
    begin
        while v < val loop
            v := v * 2;
            n := n + 1;
        end loop;
        if n = 0 then
            return 1;
        end if;
        return n;
    end function;

    ---------------------------------------------------------------------------
    -- Tag array entry: valid(1) + vmid(4) + vpn(36) = 41 bits
    ---------------------------------------------------------------------------
    constant TAG_VALID_BIT : natural := 40;
    constant TAG_VMID_HI   : natural := 39;
    constant TAG_VMID_LO   : natural := 36;
    constant TAG_VPN_HI    : natural := 35;
    constant TAG_VPN_LO    : natural := 0;

    type tag_array_t is array (0 to NUM_ENTRIES - 1)
        of std_logic_vector(40 downto 0);

    ---------------------------------------------------------------------------
    -- Data array entry: ppn(40) + perms(5) = 45 bits
    ---------------------------------------------------------------------------
    constant DATA_PPN_HI   : natural := 44;
    constant DATA_PPN_LO   : natural := 5;
    constant DATA_PERMS_HI : natural := 4;
    constant DATA_PERMS_LO : natural := 0;

    type data_array_t is array (0 to NUM_ENTRIES - 1)
        of std_logic_vector(44 downto 0);

    ---------------------------------------------------------------------------
    -- Permission bit indices within perms(4:0)
    ---------------------------------------------------------------------------
    constant PERM_READ     : natural := 0;
    constant PERM_WRITE    : natural := 1;
    constant PERM_UNCACHED : natural := 2;
    constant PERM_EXEC     : natural := 3;
    constant PERM_GLOBAL   : natural := 4;

    ---------------------------------------------------------------------------
    -- Internal signals
    ---------------------------------------------------------------------------
    signal tags   : tag_array_t  := (others => (others => '0'));
    signal data   : data_array_t := (others => (others => '0'));

    -- FIFO eviction pointer
    signal fill_ptr : unsigned(clog2(NUM_ENTRIES) - 1 downto 0) := (others => '0');

    -- Output register (decomposed — GHDL synthesis workaround)
    signal resp_valid : std_logic := '0';
    signal resp_hit   : std_logic := '0';
    signal resp_fault : std_logic := '0';
    signal resp_pa    : std_logic_vector(63 downto 0) := (others => '0');
    signal resp_tag   : std_logic_vector(7 downto 0)  := (others => '0');

begin

    resp <= (valid => resp_valid, hit => resp_hit, fault => resp_fault,
             pa => resp_pa, tag => resp_tag);

    process(clk)
        variable hit_found : boolean;
        variable hit_ppn   : std_logic_vector(39 downto 0);
        variable hit_perms : std_logic_vector(4 downto 0);
        variable fault_v   : std_logic;
        variable req_vpn   : std_logic_vector(35 downto 0);
        variable inv_vpn   : std_logic_vector(35 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                tags      <= (others => (others => '0'));
                data      <= (others => (others => '0'));
                fill_ptr  <= (others => '0');
                resp_valid <= '0';
                resp_hit   <= '0';
                resp_fault <= '0';
                resp_pa    <= (others => '0');
                resp_tag   <= (others => '0');
            else
                -- Default: clear response valid
                resp_valid <= '0';
                resp_hit   <= '0';
                resp_fault <= '0';
                resp_pa    <= (others => '0');
                resp_tag   <= (others => '0');

                ---------------------------------------------------------------
                -- Lookup
                ---------------------------------------------------------------
                if req.valid = '1' then
                    hit_found := false;
                    hit_ppn   := (others => '0');
                    hit_perms := (others => '0');
                    fault_v   := '0';
                    req_vpn   := req.va(47 downto 12);

                    for i in 0 to NUM_ENTRIES - 1 loop
                        if tags(i)(TAG_VALID_BIT) = '1'
                           and tags(i)(TAG_VMID_HI downto TAG_VMID_LO) = req.vmid
                           and tags(i)(TAG_VPN_HI downto TAG_VPN_LO) = req_vpn then
                            hit_found := true;
                            hit_ppn   := data(i)(DATA_PPN_HI downto DATA_PPN_LO);
                            hit_perms := data(i)(DATA_PERMS_HI downto DATA_PERMS_LO);
                        end if;
                    end loop;

                    resp_valid <= '1';
                    resp_tag   <= req.tag;

                    if hit_found then
                        resp_hit <= '1';
                        resp_pa  <= x"000" & hit_ppn & req.va(11 downto 0);

                        if req.access_type = ACCESS_READ and hit_perms(PERM_READ) = '0' then
                            fault_v := '1';
                        end if;
                        if req.access_type = ACCESS_WRITE and hit_perms(PERM_WRITE) = '0' then
                            fault_v := '1';
                        end if;
                        if req.access_type = ACCESS_EXEC and hit_perms(PERM_EXEC) = '0' then
                            fault_v := '1';
                        end if;
                        resp_fault <= fault_v;
                    else
                        resp_hit <= '0';
                    end if;
                end if;

                ---------------------------------------------------------------
                -- Fill
                ---------------------------------------------------------------
                if fill_valid = '1' then
                    tags(safe_to_nat(fill_ptr))(TAG_VALID_BIT) <= '1';
                    tags(safe_to_nat(fill_ptr))(TAG_VMID_HI downto TAG_VMID_LO) <= fill_vmid;
                    tags(safe_to_nat(fill_ptr))(TAG_VPN_HI downto TAG_VPN_LO)   <= fill_vpn;

                    data(safe_to_nat(fill_ptr))(DATA_PPN_HI downto DATA_PPN_LO)     <= fill_ppn;
                    data(safe_to_nat(fill_ptr))(DATA_PERMS_HI downto DATA_PERMS_LO) <= fill_perms;

                    if safe_to_nat(fill_ptr) = NUM_ENTRIES - 1 then
                        fill_ptr <= (others => '0');
                    else
                        fill_ptr <= fill_ptr + 1;
                    end if;
                end if;

                ---------------------------------------------------------------
                -- Invalidation
                ---------------------------------------------------------------
                if inv_valid = '1' then
                    inv_vpn := inv_va(47 downto 12);

                    for i in 0 to NUM_ENTRIES - 1 loop
                        if inv_mode = INV_GLOBAL then
                            tags(i)(TAG_VALID_BIT) <= '0';
                        elsif inv_mode = INV_BY_VMID then
                            if tags(i)(TAG_VMID_HI downto TAG_VMID_LO) = inv_vmid then
                                tags(i)(TAG_VALID_BIT) <= '0';
                            end if;
                        elsif inv_mode = INV_BY_VA then
                            if tags(i)(TAG_VPN_HI downto TAG_VPN_LO) = inv_vpn then
                                tags(i)(TAG_VALID_BIT) <= '0';
                            end if;
                        end if;
                    end loop;
                end if;

            end if;
        end if;
    end process;

end architecture rtl;
