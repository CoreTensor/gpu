-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- vm_walker.vhd
-- Standard: VHDL-2008
-- 4-level page table walker for GPU virtual memory.
-- Walks L4 -> L3 -> L2 -> L1, issuing single-beat DMA reads to fetch PTEs.
-- Checks present bit at each level, permission bits at leaf (L1).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity vm_walker is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Walk request
        req         : in  walker_req_t;
        req_ready   : out std_logic;

        -- Walk response
        resp        : out walker_resp_t;

        -- DMA read channel
        dma_rd_req  : out dma_rd_req_t;
        dma_rd_resp : in  dma_rd_resp_t
    );
end entity vm_walker;

architecture rtl of vm_walker is

    type walk_state_t is (
        W_IDLE,
        W_L4_REQ,
        W_L4_DATA,
        W_L3_REQ,
        W_L3_DATA,
        W_L2_REQ,
        W_L2_DATA,
        W_L1_REQ,
        W_L1_DATA,
        W_DONE,
        W_FAULT
    );

    signal state : walk_state_t := W_IDLE;

    -- Latched request fields
    signal lat_vmid        : std_logic_vector(3 downto 0)  := (others => '0');
    signal lat_va          : std_logic_vector(63 downto 0) := (others => '0');
    signal lat_access_type : std_logic_vector(1 downto 0)  := (others => '0');

    -- Current table base for each level
    signal table_base : unsigned(63 downto 0) := (others => '0');

    -- Extracted PTE
    signal pte : pte64_t := PTE64_INIT;

    -- Result physical address (latched in L1_DATA, output in DONE)
    signal result_pa : std_logic_vector(63 downto 0) := (others => '0');

    -- Fault reason
    signal fault_reason_r : std_logic_vector(31 downto 0) := (others => '0');

    -- Output registers (decomposed — GHDL synthesis workaround)
    signal rr_valid    : std_logic := '0';
    signal rr_addr     : std_logic_vector(63 downto 0) := (others => '0');
    signal rr_len      : std_logic_vector(8 downto 0)  := (others => '0');
    signal resp_valid  : std_logic := '0';
    signal resp_hit    : std_logic := '0';
    signal resp_fault  : std_logic := '0';
    signal resp_pa     : std_logic_vector(63 downto 0) := (others => '0');
    signal resp_fault_reason : std_logic_vector(31 downto 0) := (others => '0');
    signal resp_vmid   : std_logic_vector(3 downto 0)  := (others => '0');
    signal resp_va     : std_logic_vector(63 downto 0) := (others => '0');
    signal req_ready_r : std_logic      := '0';

    -- Address bit 3 latched from PTE fetch address (selects 8-byte half)
    signal pte_addr_bit3 : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Compute PTE address: table_base + index * 8
    ---------------------------------------------------------------------------
    function pte_addr(base : unsigned(63 downto 0);
                      idx  : std_logic_vector(8 downto 0))
        return unsigned is
    begin
        return base + resize(unsigned(idx) & "000", 64);
    end function;

    ---------------------------------------------------------------------------
    -- Align address to 16-byte boundary (clear bits [3:0])
    ---------------------------------------------------------------------------
    function align16(addr : unsigned(63 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(63 downto 0);
    begin
        result := std_logic_vector(addr);
        result(3 downto 0) := "0000";
        return result;
    end function;

    ---------------------------------------------------------------------------
    -- Extract PTE from 128-bit DMA data based on address bit 3.
    ---------------------------------------------------------------------------
    function extract_pte(data : std_logic_vector(127 downto 0);
                         addr_bit3 : std_logic)
        return pte64_t is
        variable raw : std_logic_vector(63 downto 0);
        variable p   : pte64_t;
    begin
        if addr_bit3 = '1' then
            raw := data(127 downto 64);
        else
            raw := data(63 downto 0);
        end if;
        p.present  := raw(0);
        p.write    := raw(1);
        p.user     := raw(2);
        p.uncached := raw(3);
        p.exec     := raw(4);
        p.global   := raw(5);
        p.ppn      := raw(51 downto 12);
        return p;
    end function;

begin

    req_ready  <= req_ready_r;
    resp       <= (valid => resp_valid, hit => resp_hit, fault => resp_fault,
                   pa => resp_pa, fault_reason => resp_fault_reason,
                   vmid => resp_vmid, va => resp_va);
    dma_rd_req <= (valid => rr_valid, addr => rr_addr, len => rr_len);

    process(clk)
        variable addr_v  : unsigned(63 downto 0);
        variable cur_pte : pte64_t;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          <= W_IDLE;
                req_ready_r    <= '0';
                rr_valid       <= '0';
                rr_addr        <= (others => '0');
                rr_len         <= (others => '0');
                resp_valid     <= '0';
                resp_hit       <= '0';
                resp_fault     <= '0';
                resp_pa        <= (others => '0');
                resp_fault_reason <= (others => '0');
                resp_vmid      <= (others => '0');
                resp_va        <= (others => '0');
                lat_vmid       <= (others => '0');
                lat_va         <= (others => '0');
                lat_access_type<= (others => '0');
                table_base     <= (others => '0');
                pte            <= PTE64_INIT;
                result_pa      <= (others => '0');
                fault_reason_r <= (others => '0');
                pte_addr_bit3  <= '0';
            else
                -- Default: clear one-shot outputs
                resp_valid <= '0';
                resp_hit   <= '0';
                resp_fault <= '0';

                case state is
                    -------------------------------------------------------
                    when W_IDLE =>
                        req_ready_r <= '1';
                        rr_valid    <= '0';

                        if req.valid = '1' and req_ready_r = '1' then
                            req_ready_r     <= '0';
                            lat_vmid        <= req.vmid;
                            lat_va          <= req.va;
                            lat_access_type <= req.access_type;
                            table_base      <= unsigned(req.pt_root);
                            state           <= W_L4_REQ;
                        end if;

                    -------------------------------------------------------
                    when W_L4_REQ =>
                        addr_v := pte_addr(table_base,
                                           lat_va(47 downto 39));
                        rr_valid <= '1';
                        rr_addr  <= align16(addr_v);
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));
                        pte_addr_bit3  <= addr_v(3);

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= W_L4_DATA;
                        end if;

                    when W_L4_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_reason_r <= FAULT_DMA_READ_ERROR;
                                state <= W_FAULT;
                            else
                                cur_pte := extract_pte(dma_rd_resp.data,
                                                       pte_addr_bit3);
                                pte <= cur_pte;
                                if cur_pte.present = '0' then
                                    fault_reason_r <= FAULT_PAGE_NOT_PRESENT;
                                    state <= W_FAULT;
                                else
                                    table_base <= resize(
                                        unsigned(cur_pte.ppn) & x"000", 64);
                                    state <= W_L3_REQ;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when W_L3_REQ =>
                        addr_v := pte_addr(table_base,
                                           lat_va(38 downto 30));
                        rr_valid <= '1';
                        rr_addr  <= align16(addr_v);
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));
                        pte_addr_bit3  <= addr_v(3);

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= W_L3_DATA;
                        end if;

                    when W_L3_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_reason_r <= FAULT_DMA_READ_ERROR;
                                state <= W_FAULT;
                            else
                                cur_pte := extract_pte(dma_rd_resp.data,
                                                       pte_addr_bit3);
                                pte <= cur_pte;
                                if cur_pte.present = '0' then
                                    fault_reason_r <= FAULT_PAGE_NOT_PRESENT;
                                    state <= W_FAULT;
                                else
                                    table_base <= resize(
                                        unsigned(cur_pte.ppn) & x"000", 64);
                                    state <= W_L2_REQ;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when W_L2_REQ =>
                        addr_v := pte_addr(table_base,
                                           lat_va(29 downto 21));
                        rr_valid <= '1';
                        rr_addr  <= align16(addr_v);
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));
                        pte_addr_bit3  <= addr_v(3);

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= W_L2_DATA;
                        end if;

                    when W_L2_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_reason_r <= FAULT_DMA_READ_ERROR;
                                state <= W_FAULT;
                            else
                                cur_pte := extract_pte(dma_rd_resp.data,
                                                       pte_addr_bit3);
                                pte <= cur_pte;
                                if cur_pte.present = '0' then
                                    fault_reason_r <= FAULT_PAGE_NOT_PRESENT;
                                    state <= W_FAULT;
                                else
                                    table_base <= resize(
                                        unsigned(cur_pte.ppn) & x"000", 64);
                                    state <= W_L1_REQ;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when W_L1_REQ =>
                        addr_v := pte_addr(table_base,
                                           lat_va(20 downto 12));
                        rr_valid <= '1';
                        rr_addr  <= align16(addr_v);
                        rr_len   <= std_logic_vector(to_unsigned(1, 9));
                        pte_addr_bit3  <= addr_v(3);

                        if rr_valid = '1' and dma_rd_resp.ready = '1' then
                            rr_valid <= '0';
                            state <= W_L1_DATA;
                        end if;

                    when W_L1_DATA =>
                        if dma_rd_resp.data_valid = '1' then
                            if dma_rd_resp.rresp_error = '1' then
                                fault_reason_r <= FAULT_DMA_READ_ERROR;
                                state <= W_FAULT;
                            else
                                cur_pte := extract_pte(dma_rd_resp.data,
                                                       pte_addr_bit3);
                                pte <= cur_pte;
                                if cur_pte.present = '0' then
                                    fault_reason_r <= FAULT_PAGE_NOT_PRESENT;
                                    state <= W_FAULT;
                                elsif lat_access_type = ACCESS_WRITE and
                                      cur_pte.write = '0' then
                                    fault_reason_r <= FAULT_PERM_VIOLATION;
                                    state <= W_FAULT;
                                elsif lat_access_type = ACCESS_EXEC and
                                      cur_pte.exec = '0' then
                                    fault_reason_r <= FAULT_PERM_VIOLATION;
                                    state <= W_FAULT;
                                else
                                    result_pa <= x"000" & cur_pte.ppn &
                                        lat_va(11 downto 0);
                                    state <= W_DONE;
                                end if;
                            end if;
                        end if;

                    -------------------------------------------------------
                    when W_DONE =>
                        resp_valid        <= '1';
                        resp_hit          <= '1';
                        resp_pa           <= result_pa;
                        resp_fault        <= '0';
                        resp_fault_reason <= (others => '0');
                        resp_vmid         <= lat_vmid;
                        resp_va           <= lat_va;
                        state <= W_IDLE;

                    -------------------------------------------------------
                    when W_FAULT =>
                        resp_valid        <= '1';
                        resp_hit          <= '0';
                        resp_pa           <= (others => '0');
                        resp_fault        <= '1';
                        resp_fault_reason <= fault_reason_r;
                        resp_vmid         <= lat_vmid;
                        resp_va           <= lat_va;
                        state <= W_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
