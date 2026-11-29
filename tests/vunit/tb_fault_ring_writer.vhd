-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_fault_ring_writer.vhd
-- Standard: VHDL-2008
-- Testbench for GPU fault ring writer

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_fault_ring_writer is
end entity tb_fault_ring_writer;

architecture sim of tb_fault_ring_writer is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Fault input
    signal fault_valid : std_logic := '0';
    signal fault_entry : fault_entry_t := FAULT_ENTRY_INIT;

    -- Ring buffer configuration
    signal fault_ring_base : std_logic_vector(63 downto 0) := (others => '0');
    signal fault_ring_size : std_logic_vector(31 downto 0) := (others => '0');

    -- DMA write
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    -- IRQ output
    signal irq_fault : std_logic;

    -- Memory model (512 bytes)
    type mem_t is array(0 to 511) of std_logic_vector(7 downto 0);
    signal mem : mem_t := (others => (others => '0'));

    -- DMA error injection
    signal inject_wr_error : std_logic := '0';

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 50 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.fault_ring_writer
        port map (
            clk             => clk,
            rst             => rst,
            fault_valid     => fault_valid,
            fault_entry     => fault_entry,
            fault_ring_base => fault_ring_base,
            fault_ring_size => fault_ring_size,
            dma_wr_req      => dma_wr_req,
            dma_wr_data     => dma_wr_data,
            dma_wr_resp     => dma_wr_resp,
            irq_fault       => irq_fault
        );

    -- DMA write responder: accept writes, store to memory
    wr_resp : process(clk)
        variable addr_v : natural;
    begin
        if rising_edge(clk) then
            dma_wr_resp.req_ready  <= '0';
            dma_wr_resp.data_ready <= '0';
            dma_wr_resp.bresp_valid <= '0';

            if dma_wr_req.valid = '1' and dma_wr_resp.req_ready = '0' then
                dma_wr_resp.req_ready <= '1';
            end if;

            if dma_wr_data.valid = '1' and dma_wr_resp.data_ready = '0' and
               dma_wr_resp.req_ready = '0' then
                addr_v := to_integer(unsigned(dma_wr_req.addr(8 downto 0)));
                for i in 0 to 15 loop
                    if dma_wr_data.strb(i) = '1' and (addr_v + i) < 512 then
                        mem(addr_v + i) <= dma_wr_data.data(i*8+7 downto i*8);
                    end if;
                end loop;
                dma_wr_resp.data_ready  <= '1';
                dma_wr_resp.bresp_valid <= '1';
                dma_wr_resp.bresp_error <= inject_wr_error;
            end if;
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        impure function mem_read32(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(31 downto 0);
        begin
            for i in 0 to 3 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        impure function mem_read64(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(63 downto 0);
        begin
            for i in 0 to 7 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        impure function mem_read16(addr : natural) return std_logic_vector is
            variable result : std_logic_vector(15 downto 0);
        begin
            for i in 0 to 1 loop
                result(i*8+7 downto i*8) := mem(addr + i);
            end loop;
            return result;
        end function;

        variable irq_count : natural;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -- Configure ring buffer
        fault_ring_base <= x"0000000000000000";
        fault_ring_size <= x"00000100";  -- 256 bytes

        -----------------------------------------------------------------
        -- Test 1: Single fault write + verify
        -----------------------------------------------------------------
        report "Test 1: Single fault write + verify";

        fault_valid       <= '1';
        fault_entry.reason <= x"DEADBEEF";
        fault_entry.engine <= x"0002";
        fault_entry.vmid   <= x"0001";
        fault_entry.va     <= x"1234567890ABCDEF";
        fault_entry.info   <= x"CAFEBABE12345678";
        wait until rising_edge(clk);
        fault_valid <= '0';
        fault_entry <= FAULT_ENTRY_INIT;

        -- Wait for irq_fault pulse (bounded loop, max 100 cycles)
        irq_count := 0;
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if irq_fault = '1' then
                irq_count := irq_count + 1;
                exit;
            end if;
        end loop;
        check(irq_count = 1, "Test1: IRQ pulse seen");

        -- Let memory settle
        wait_cycles(2);

        -- Check memory at offset 0 (beat 0: reason, engine, vmid, va)
        check(mem_read32(0)  = x"DEADBEEF",       "Test1: reason at offset 0");
        check(mem_read16(4)  = x"0002",            "Test1: engine at offset 4");
        check(mem_read16(6)  = x"0001",            "Test1: vmid at offset 6");
        check(mem_read64(8)  = x"1234567890ABCDEF","Test1: va at offset 8");

        -- Check memory at offset 16 (beat 1: info)
        check(mem_read64(16) = x"CAFEBABE12345678","Test1: info at offset 16");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: 3 consecutive faults
        -----------------------------------------------------------------
        report "Test 2: 3 consecutive faults";

        -- Clear memory
        -- (not strictly needed, but helps verify correct offsets)

        -- Fault 2a: at expected offset 32
        fault_valid       <= '1';
        fault_entry.reason <= x"00000001";
        fault_entry.engine <= x"0010";
        fault_entry.vmid   <= x"0002";
        fault_entry.va     <= x"AAAAAAAAAAAAAAAA";
        fault_entry.info   <= x"BBBBBBBBBBBBBBBB";
        wait until rising_edge(clk);
        fault_valid <= '0';
        fault_entry <= FAULT_ENTRY_INIT;

        irq_count := 0;
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if irq_fault = '1' then
                irq_count := irq_count + 1;
                exit;
            end if;
        end loop;
        check(irq_count = 1, "Test2a: IRQ pulse seen");
        wait_cycles(2);

        check(mem_read32(32) = x"00000001",        "Test2a: reason at offset 32");
        check(mem_read16(36) = x"0010",             "Test2a: engine at offset 36");
        check(mem_read16(38) = x"0002",             "Test2a: vmid at offset 38");
        check(mem_read64(40) = x"AAAAAAAAAAAAAAAA", "Test2a: va at offset 40");
        check(mem_read64(48) = x"BBBBBBBBBBBBBBBB", "Test2a: info at offset 48");

        -- Fault 2b: at expected offset 64
        fault_valid       <= '1';
        fault_entry.reason <= x"00000002";
        fault_entry.engine <= x"0020";
        fault_entry.vmid   <= x"0003";
        fault_entry.va     <= x"CCCCCCCCCCCCCCCC";
        fault_entry.info   <= x"DDDDDDDDDDDDDDDD";
        wait until rising_edge(clk);
        fault_valid <= '0';
        fault_entry <= FAULT_ENTRY_INIT;

        irq_count := 0;
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if irq_fault = '1' then
                irq_count := irq_count + 1;
                exit;
            end if;
        end loop;
        check(irq_count = 1, "Test2b: IRQ pulse seen");
        wait_cycles(2);

        check(mem_read32(64) = x"00000002",        "Test2b: reason at offset 64");
        check(mem_read16(68) = x"0020",             "Test2b: engine at offset 68");
        check(mem_read16(70) = x"0003",             "Test2b: vmid at offset 70");
        check(mem_read64(72) = x"CCCCCCCCCCCCCCCC", "Test2b: va at offset 72");
        check(mem_read64(80) = x"DDDDDDDDDDDDDDDD", "Test2b: info at offset 80");

        -- Fault 2c: at expected offset 96
        fault_valid       <= '1';
        fault_entry.reason <= x"00000003";
        fault_entry.engine <= x"0030";
        fault_entry.vmid   <= x"0004";
        fault_entry.va     <= x"EEEEEEEEEEEEEEEE";
        fault_entry.info   <= x"FFFFFFFFFFFFFFFF";
        wait until rising_edge(clk);
        fault_valid <= '0';
        fault_entry <= FAULT_ENTRY_INIT;

        irq_count := 0;
        for i in 1 to 100 loop
            wait until rising_edge(clk);
            if irq_fault = '1' then
                irq_count := irq_count + 1;
                exit;
            end if;
        end loop;
        check(irq_count = 1, "Test2c: IRQ pulse seen");
        wait_cycles(2);

        check(mem_read32(96)  = x"00000003",        "Test2c: reason at offset 96");
        check(mem_read16(100) = x"0030",             "Test2c: engine at offset 100");
        check(mem_read16(102) = x"0004",             "Test2c: vmid at offset 102");
        check(mem_read64(104) = x"EEEEEEEEEEEEEEEE", "Test2c: va at offset 104");
        check(mem_read64(112) = x"FFFFFFFFFFFFFFFF",  "Test2c: info at offset 112");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: wptr wrap
        -----------------------------------------------------------------
        report "Test 3: wptr wrap";

        -- Reset DUT to start wptr from 0
        rst <= '1';
        wait_cycles(3);
        rst <= '0';
        wait_cycles(2);

        -- Clear memory
        -- (reset does not clear mem signal; overwrite check areas)

        -- Set ring size to 128 bytes (4 entries of 32 bytes)
        fault_ring_base <= x"0000000000000000";
        fault_ring_size <= x"00000080";  -- 128 bytes

        -- Write 5 faults: entries 0..4
        -- Entry wptr offsets (mod 128): 0, 32, 64, 96, 0 (wraps)
        for f in 0 to 4 loop
            fault_valid       <= '1';
            fault_entry.reason <= std_logic_vector(to_unsigned(f + 100, 32));
            fault_entry.engine <= std_logic_vector(to_unsigned(f, 16));
            fault_entry.vmid   <= std_logic_vector(to_unsigned(f + 10, 16));
            fault_entry.va     <= std_logic_vector(to_unsigned(f * 4096, 64));
            fault_entry.info   <= std_logic_vector(to_unsigned(f * 256, 64));
            wait until rising_edge(clk);
            fault_valid <= '0';
            fault_entry <= FAULT_ENTRY_INIT;

            -- Wait for IRQ
            for i in 1 to 100 loop
                wait until rising_edge(clk);
                if irq_fault = '1' then
                    exit;
                end if;
            end loop;
            wait_cycles(2);
        end loop;

        -- After 5 writes, the 5th fault (f=4) should be at offset 0 (wraps)
        -- f=4: reason=104, engine=4, vmid=14, va=16384, info=1024
        check(mem_read32(0)  = std_logic_vector(to_unsigned(104, 32)),
              "Test3: wrap reason at offset 0");
        check(mem_read16(4)  = std_logic_vector(to_unsigned(4, 16)),
              "Test3: wrap engine at offset 4");
        check(mem_read16(6)  = std_logic_vector(to_unsigned(14, 16)),
              "Test3: wrap vmid at offset 6");
        check(mem_read64(8)  = std_logic_vector(to_unsigned(4 * 4096, 64)),
              "Test3: wrap va at offset 8");
        check(mem_read64(16) = std_logic_vector(to_unsigned(4 * 256, 64)),
              "Test3: wrap info at offset 16");

        -- Verify that entry at offset 32 still has fault f=1 (not overwritten)
        -- f=1: reason=101, engine=1, vmid=11, va=4096, info=256
        check(mem_read32(32) = std_logic_vector(to_unsigned(101, 32)),
              "Test3: f=1 reason at offset 32 intact");
        check(mem_read16(36) = std_logic_vector(to_unsigned(1, 16)),
              "Test3: f=1 engine at offset 36 intact");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: DMA write error (fault-on-fault)
        -----------------------------------------------------------------
        report "Test 4: DMA write error (fault-on-fault)";

        -- Reset DUT
        rst <= '1';
        wait_cycles(3);
        rst <= '0';
        wait_cycles(2);

        fault_ring_base <= x"0000000000000000";
        fault_ring_size <= x"00000100";

        inject_wr_error <= '1';

        -- Submit a fault entry with DMA write errors enabled
        fault_valid       <= '1';
        fault_entry.reason <= x"AABBCCDD";
        fault_entry.engine <= x"0005";
        fault_entry.vmid   <= x"0006";
        fault_entry.va     <= x"1111111122222222";
        fault_entry.info   <= x"3333333344444444";
        wait until rising_edge(clk);
        fault_valid <= '0';
        fault_entry <= FAULT_ENTRY_INIT;

        -- Module should still complete (can't fault-on-fault) and pulse IRQ
        irq_count := 0;
        for i in 1 to 200 loop
            wait until rising_edge(clk);
            if irq_fault = '1' then
                irq_count := irq_count + 1;
                exit;
            end if;
        end loop;
        check(irq_count = 1, "Test4: IRQ pulse seen despite DMA error");

        inject_wr_error <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL FAULT RING WRITER TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
