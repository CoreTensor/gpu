-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_sm_sharedmem.vhd
-- Standard: VHDL-2008
-- Testbench for sm_sharedmem: single-lane write/read, multi-lane,
-- different address regions, exec mask filtering, workgroup isolation.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity tb_sm_sharedmem is
end entity tb_sm_sharedmem;

architecture sim of tb_sm_sharedmem is

    constant NUM_LANES : positive := 16;
    constant MEM_SIZE  : positive := 16384;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Request interface
    signal req_valid : std_logic := '0';
    signal req_wen   : std_logic := '0';
    signal req_addrs : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_wdata : std_logic_vector(NUM_LANES*32-1 downto 0) := (others => '0');
    signal req_exec  : std_logic_vector(NUM_LANES-1 downto 0)    := (others => '0');
    signal req_ready : std_logic;

    -- Response interface
    signal resp_valid : std_logic;
    signal resp_rdata : std_logic_vector(NUM_LANES*32-1 downto 0);

    ---------------------------------------------------------------------------
    -- Helper functions
    ---------------------------------------------------------------------------

    function set_lane_addr(addrs : std_logic_vector;
                           lane  : natural;
                           addr  : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(addrs'range) := addrs;
    begin
        result(lane*32+31 downto lane*32) := addr;
        return result;
    end function;

    function set_lane_data(data : std_logic_vector;
                           lane : natural;
                           val  : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable result : std_logic_vector(data'range) := data;
    begin
        result(lane*32+31 downto lane*32) := val;
        return result;
    end function;

    function get_lane(data : std_logic_vector; lane : natural)
        return std_logic_vector is
    begin
        return data(lane*32+31 downto lane*32);
    end function;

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

    dut : entity work.sm_sharedmem
        generic map (
            NUM_LANES => NUM_LANES,
            MEM_SIZE  => MEM_SIZE
        )
        port map (
            clk        => clk,
            rst        => rst,
            req_valid  => req_valid,
            req_wen    => req_wen,
            req_addrs  => req_addrs,
            req_wdata  => req_wdata,
            req_exec   => req_exec,
            req_ready  => req_ready,
            resp_valid => resp_valid,
            resp_rdata => resp_rdata
        );

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- Issue a request and wait for response
        procedure do_request(wen   : std_logic;
                             addrs : std_logic_vector;
                             wdata : std_logic_vector;
                             exec  : std_logic_vector) is
        begin
            -- Wait until ready
            if req_ready /= '1' then
                wait until req_ready = '1' and rising_edge(clk);
            end if;

            req_valid <= '1';
            req_wen   <= wen;
            req_addrs <= addrs;
            req_wdata <= wdata;
            req_exec  <= exec;
            wait until rising_edge(clk);
            req_valid <= '0';

            -- Wait for FSM to reach SM_DONE (resp_valid = '1')
            wait until resp_valid = '1' and rising_edge(clk);
            -- One extra cycle so stim sees settled output
            wait until rising_edge(clk);
        end procedure;

        variable addrs_v : std_logic_vector(NUM_LANES*32-1 downto 0);
        variable wdata_v : std_logic_vector(NUM_LANES*32-1 downto 0);
        variable exec_v  : std_logic_vector(NUM_LANES-1 downto 0);

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Write and read back single lane
        -----------------------------------------------------------------
        report "Test 1: Write and read back single lane";

        -- Lane 0 writes 0xDEADBEEF to byte address 0x0000
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000000");
        wdata_v := set_lane_data(wdata_v, 0, x"DEADBEEF");
        exec_v(0) := '1';

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Lane 0 reads from byte address 0x0000
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000000");
        exec_v(0) := '1';

        do_request('0', addrs_v, wdata_v, exec_v);

        check(get_lane(resp_rdata, 0) = x"DEADBEEF",
              "T1: lane 0 read should be 0xDEADBEEF");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Write multiple lanes, read back
        -----------------------------------------------------------------
        report "Test 2: Write multiple lanes, read back";

        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        -- Lanes 0-3 write to 0x0000, 0x0004, 0x0008, 0x000C
        addrs_v := set_lane_addr(addrs_v, 0, x"00000000");
        addrs_v := set_lane_addr(addrs_v, 1, x"00000004");
        addrs_v := set_lane_addr(addrs_v, 2, x"00000008");
        addrs_v := set_lane_addr(addrs_v, 3, x"0000000C");

        wdata_v := set_lane_data(wdata_v, 0, x"000000A0");
        wdata_v := set_lane_data(wdata_v, 1, x"000000A1");
        wdata_v := set_lane_data(wdata_v, 2, x"000000A2");
        wdata_v := set_lane_data(wdata_v, 3, x"000000A3");

        exec_v(3 downto 0) := "1111";

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Read back the same addresses
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000000");
        addrs_v := set_lane_addr(addrs_v, 1, x"00000004");
        addrs_v := set_lane_addr(addrs_v, 2, x"00000008");
        addrs_v := set_lane_addr(addrs_v, 3, x"0000000C");

        exec_v(3 downto 0) := "1111";

        do_request('0', addrs_v, wdata_v, exec_v);

        check(get_lane(resp_rdata, 0) = x"000000A0",
              "T2: lane 0 = 0xA0");
        check(get_lane(resp_rdata, 1) = x"000000A1",
              "T2: lane 1 = 0xA1");
        check(get_lane(resp_rdata, 2) = x"000000A2",
              "T2: lane 2 = 0xA2");
        check(get_lane(resp_rdata, 3) = x"000000A3",
              "T2: lane 3 = 0xA3");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Different address regions
        -----------------------------------------------------------------
        report "Test 3: Different address regions";

        -- Lane 0 writes to 0x1000 (word 1024)
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00001000");
        wdata_v := set_lane_data(wdata_v, 0, x"CAFE0001");
        exec_v(0) := '1';

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Lane 1 writes to 0x2000 (word 2048)
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 1, x"00002000");
        wdata_v := set_lane_data(wdata_v, 1, x"CAFE0002");
        exec_v(1) := '1';

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Read both back: lane 0 reads 0x1000, lane 1 reads 0x2000
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00001000");
        addrs_v := set_lane_addr(addrs_v, 1, x"00002000");
        exec_v(0) := '1';
        exec_v(1) := '1';

        do_request('0', addrs_v, wdata_v, exec_v);

        check(get_lane(resp_rdata, 0) = x"CAFE0001",
              "T3: lane 0 (addr 0x1000) = 0xCAFE0001");
        check(get_lane(resp_rdata, 1) = x"CAFE0002",
              "T3: lane 1 (addr 0x2000) = 0xCAFE0002");

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Exec mask - only active lanes write
        -----------------------------------------------------------------
        report "Test 4: Exec mask - only active lanes write";

        -- First, zero out addresses 0x0100..0x013C (words 64..79)
        -- by writing 0 with all 16 lanes
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := x"FFFF";

        for i in 0 to 15 loop
            addrs_v := set_lane_addr(addrs_v, i,
                std_logic_vector(to_unsigned(16#0100# + i*4, 32)));
            wdata_v := set_lane_data(wdata_v, i, x"00000000");
        end loop;

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Now write with exec_mask = 0x000F (only lanes 0-3 active)
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := x"000F";  -- only lanes 0-3

        for i in 0 to 15 loop
            addrs_v := set_lane_addr(addrs_v, i,
                std_logic_vector(to_unsigned(16#0100# + i*4, 32)));
            wdata_v := set_lane_data(wdata_v, i,
                std_logic_vector(to_unsigned(16#BB00# + i, 32)));
        end loop;

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Read all 16 addresses back
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := x"FFFF";

        for i in 0 to 15 loop
            addrs_v := set_lane_addr(addrs_v, i,
                std_logic_vector(to_unsigned(16#0100# + i*4, 32)));
        end loop;

        do_request('0', addrs_v, wdata_v, exec_v);

        -- Lanes 0-3 should have the written values
        for i in 0 to 3 loop
            check(get_lane(resp_rdata, i) =
                  std_logic_vector(to_unsigned(16#BB00# + i, 32)),
                  "T4: lane " & integer'image(i) & " has written value");
        end loop;

        -- Lanes 4-15 should still be 0 (exec mask prevented write)
        for i in 4 to 15 loop
            check(get_lane(resp_rdata, i) = x"00000000",
                  "T4: lane " & integer'image(i) & " = 0 (masked off)");
        end loop;

        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: Workgroup isolation (latest write wins)
        -----------------------------------------------------------------
        report "Test 5: Workgroup isolation (latest write wins)";

        -- Write value A to address 0x100 from lane 0
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000100");
        wdata_v := set_lane_data(wdata_v, 0, x"AAAAAAAA");
        exec_v(0) := '1';

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Read back -> should be A
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000100");
        exec_v(0) := '1';

        do_request('0', addrs_v, wdata_v, exec_v);

        check(get_lane(resp_rdata, 0) = x"AAAAAAAA",
              "T5: first read = 0xAAAAAAAA");

        -- Write value B to same address 0x100 from lane 0
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000100");
        wdata_v := set_lane_data(wdata_v, 0, x"BBBBBBBB");
        exec_v(0) := '1';

        do_request('1', addrs_v, wdata_v, exec_v);

        -- Read back -> should be B (latest write wins)
        addrs_v := (others => '0');
        wdata_v := (others => '0');
        exec_v  := (others => '0');

        addrs_v := set_lane_addr(addrs_v, 0, x"00000100");
        exec_v(0) := '1';

        do_request('0', addrs_v, wdata_v, exec_v);

        check(get_lane(resp_rdata, 0) = x"BBBBBBBB",
              "T5: second read = 0xBBBBBBBB (latest write wins)");

        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL SM_SHAREDMEM TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
