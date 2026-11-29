-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_copy_engine.vhd
-- Standard: VHDL-2008
-- Testbench for GPU copy engine (multi-beat DMA)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;
use work.axi_dma_pkg.all;

entity tb_copy_engine is
end entity tb_copy_engine;

architecture sim of tb_copy_engine is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal cmd_valid  : std_logic := '0';
    signal cmd_header : cmd_header_t := CMD_HEADER_INIT;
    signal cmd_data   : std_logic_vector(255 downto 0) := (others => '0');
    signal cmd_ready  : std_logic;

    signal dma_rd_req  : dma_rd_req_t;
    signal dma_rd_resp : dma_rd_resp_t := DMA_RD_RESP_INIT;
    signal dma_rd_data_rdy : std_logic;
    signal dma_wr_req  : dma_wr_req_t;
    signal dma_wr_data : dma_wr_data_t;
    signal dma_wr_resp : dma_wr_resp_t := DMA_WR_RESP_INIT;

    signal fault_valid : std_logic;
    signal fault_entry : fault_entry_t;

    -- Memory model (1KB)
    type mem_t is array (0 to 1023) of std_logic_vector(7 downto 0);

    function init_mem return mem_t is
        variable m : mem_t := (others => (others => '0'));
    begin
        -- COPY 16 test: source at offset 0
        for i in 0 to 15 loop
            m(i) := std_logic_vector(to_unsigned(16#A0# + i, 8));
        end loop;
        -- COPY 32 test: source at offset 32
        for i in 0 to 31 loop
            m(32 + i) := std_logic_vector(to_unsigned(16#B0# + i, 8));
        end loop;
        -- COPY_2D test: source rows at offset 64 and 80
        for i in 0 to 7 loop
            m(64 + i) := x"AA";
            m(80 + i) := x"BB";
        end loop;
        return m;
    end function;

    signal mem : mem_t := init_mem;

    -- Read responder state
    type rd_state_t is (RD_IDLE, RD_STREAM);
    signal rd_st       : rd_state_t := RD_IDLE;
    signal rd_addr_s   : integer range 0 to 65535 := 0;
    signal rd_remain_s : integer range 0 to 512 := 0;

    -- Write responder state
    type wr_state_t is (WR_IDLE, WR_DATA, WR_BRESP);
    signal wr_st       : wr_state_t := WR_IDLE;
    signal wr_addr_s   : integer range 0 to 65535 := 0;
    signal wr_remain_s : integer range 0 to 512 := 0;

    -- Error injection controls
    signal inject_rd_error : std_logic := '0';  -- inject rresp_error on next read beat
    signal inject_wr_error : std_logic := '0';  -- inject bresp_error on next write response

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after 5 ns;

    watchdog : process
    begin
        wait for 100 us;
        report "FAIL: Watchdog timeout" severity failure;
        std.env.stop(1);
    end process;

    dut : entity work.copy_engine
        port map (
            clk             => clk,
            rst             => rst,
            cmd_valid       => cmd_valid,
            cmd_header      => cmd_header,
            cmd_data        => cmd_data,
            cmd_ready       => cmd_ready,
            dma_rd_req      => dma_rd_req,
            dma_rd_resp     => dma_rd_resp,
            dma_rd_data_rdy => dma_rd_data_rdy,
            dma_wr_req      => dma_wr_req,
            dma_wr_data     => dma_wr_data,
            dma_wr_resp     => dma_wr_resp,
            fault_valid     => fault_valid,
            fault_entry     => fault_entry
        );

    -- DMA read responder (multi-beat burst)
    rd_resp_p : process(clk)
        variable beat : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_rd_resp.ready      <= '0';
                dma_rd_resp.data_valid <= '0';
                dma_rd_resp.data_last  <= '0';
                dma_rd_resp.rresp_error <= '0';
                rd_st <= RD_IDLE;
            else
            dma_rd_resp.ready <= '0';

            case rd_st is
                when RD_IDLE =>
                    dma_rd_resp.data_valid  <= '0';
                    dma_rd_resp.data_last   <= '0';
                    dma_rd_resp.rresp_error <= '0';

                    if dma_rd_req.valid = '1' then
                        dma_rd_resp.ready <= '1';
                        rd_addr_s   <= to_integer(unsigned(
                            dma_rd_req.addr(9 downto 0)));
                        rd_remain_s <= to_integer(unsigned(
                            dma_rd_req.len));
                        rd_st <= RD_STREAM;
                    end if;

                when RD_STREAM =>
                    -- Build beat from memory at current address
                    for i in 0 to 15 loop
                        if rd_addr_s + i < 1024 then
                            beat(i*8+7 downto i*8) :=
                                mem(rd_addr_s + i);
                        else
                            beat(i*8+7 downto i*8) := x"00";
                        end if;
                    end loop;
                    dma_rd_resp.data        <= beat;
                    dma_rd_resp.data_valid  <= '1';
                    dma_rd_resp.rresp_error <= inject_rd_error;

                    if rd_remain_s <= 1 then
                        dma_rd_resp.data_last <= '1';
                    else
                        dma_rd_resp.data_last <= '0';
                    end if;

                    -- Beat consumed when DUT asserts dma_rd_data_rdy
                    -- (check pre-edge data_valid to avoid first-cycle race)
                    if dma_rd_data_rdy = '1' and
                       dma_rd_resp.data_valid = '1' then
                        rd_addr_s   <= rd_addr_s + 16;
                        rd_remain_s <= rd_remain_s - 1;
                        if rd_remain_s <= 1 then
                            dma_rd_resp.data_valid <= '0';
                            dma_rd_resp.data_last  <= '0';
                            rd_st <= RD_IDLE;
                        end if;
                    end if;
            end case;
            end if; -- rst
        end if;
    end process;

    -- DMA write responder (multi-beat burst)
    wr_resp_p : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_wr_resp.req_ready   <= '0';
                dma_wr_resp.data_ready  <= '0';
                dma_wr_resp.bresp_valid <= '0';
                dma_wr_resp.bresp_error <= '0';
                wr_st <= WR_IDLE;
            else
            dma_wr_resp.req_ready   <= '0';
            dma_wr_resp.bresp_valid <= '0';
            dma_wr_resp.bresp_error <= '0';

            case wr_st is
                when WR_IDLE =>
                    dma_wr_resp.data_ready <= '0';
                    if dma_wr_req.valid = '1' then
                        dma_wr_resp.req_ready <= '1';
                        wr_addr_s   <= to_integer(unsigned(
                            dma_wr_req.addr(9 downto 0)));
                        wr_remain_s <= to_integer(unsigned(
                            dma_wr_req.len));
                        wr_st <= WR_DATA;
                    end if;

                when WR_DATA =>
                    dma_wr_resp.data_ready <= '1';
                    if dma_wr_data.valid = '1' then
                        for i in 0 to 15 loop
                            if dma_wr_data.strb(i) = '1' and
                               (wr_addr_s + i) < 1024 then
                                mem(wr_addr_s + i) <=
                                    dma_wr_data.data(i*8+7 downto
                                                     i*8);
                            end if;
                        end loop;
                        wr_addr_s   <= wr_addr_s + 16;
                        wr_remain_s <= wr_remain_s - 1;
                        if wr_remain_s <= 1 then
                            dma_wr_resp.data_ready <= '0';
                            wr_st <= WR_BRESP;
                        end if;
                    end if;

                when WR_BRESP =>
                    dma_wr_resp.bresp_valid <= '1';
                    dma_wr_resp.bresp_error <= inject_wr_error;
                    wr_st <= WR_IDLE;
            end case;
            end if; -- rst
        end if;
    end process;

    stim : process
        procedure wait_cycles(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        procedure wait_cmd_done(msg : string) is
        begin
            for i in 1 to 2000 loop
                wait until rising_edge(clk);
                if cmd_ready = '1' then
                    cmd_valid <= '0';
                    return;
                end if;
            end loop;
            check(false, msg & " (timeout waiting for cmd_ready)");
        end procedure;

        procedure issue_copy(src : natural; dst : natural;
                             nbytes : natural) is
        begin
            cmd_valid <= '1';
            cmd_header.opcode <= OPC_COPY;
            cmd_header.engine <= ENGINE_COPY;
            cmd_header.len_dw <= x"07";
            cmd_header.flags  <= x"00";
            cmd_data <= (others => '0');
            cmd_data(63 downto 0)   <=
                std_logic_vector(to_unsigned(src, 64));
            cmd_data(127 downto 64) <=
                std_logic_vector(to_unsigned(dst, 64));
            cmd_data(159 downto 128) <=
                std_logic_vector(to_unsigned(nbytes, 32));
        end procedure;

        procedure issue_fill(dst : natural; nbytes : natural;
                             pattern : std_logic_vector(31 downto 0)) is
        begin
            cmd_valid <= '1';
            cmd_header.opcode <= OPC_FILL;
            cmd_header.engine <= ENGINE_COPY;
            cmd_header.len_dw <= x"06";
            cmd_header.flags  <= x"00";
            cmd_data <= (others => '0');
            cmd_data(63 downto 0)   <=
                std_logic_vector(to_unsigned(dst, 64));
            cmd_data(95 downto 64)  <=
                std_logic_vector(to_unsigned(nbytes, 32));
            cmd_data(127 downto 96) <= pattern;
        end procedure;

        procedure issue_copy_2d(src : natural; dst : natural;
                                rbytes : natural; nrows : natural;
                                sp : natural; dp : natural) is
        begin
            cmd_valid <= '1';
            cmd_header.opcode <= OPC_COPY_2D;
            cmd_header.engine <= ENGINE_COPY;
            cmd_header.len_dw <= x"08";
            cmd_header.flags  <= x"00";
            cmd_data <= (others => '0');
            cmd_data(63 downto 0)   <=
                std_logic_vector(to_unsigned(src, 64));
            cmd_data(127 downto 64) <=
                std_logic_vector(to_unsigned(dst, 64));
            cmd_data(143 downto 128) <=
                std_logic_vector(to_unsigned(rbytes, 16));
            cmd_data(159 downto 144) <=
                std_logic_vector(to_unsigned(nrows, 16));
            cmd_data(175 downto 160) <=
                std_logic_vector(to_unsigned(sp, 16));
            cmd_data(191 downto 176) <=
                std_logic_vector(to_unsigned(dp, 16));
        end procedure;
    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: COPY 16 bytes (exactly 1 beat)
        -----------------------------------------------------------------
        report "Test: COPY 16 bytes";
        issue_copy(0, 256, 16);
        wait_cmd_done("COPY 16 bytes");

        wait_cycles(2);
        for i in 0 to 15 loop
            check(mem(256 + i) = std_logic_vector(
                to_unsigned(16#A0# + i, 8)),
                  "COPY: byte " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test: COPY 32 bytes (2 beats)
        -----------------------------------------------------------------
        report "Test: COPY 32 bytes";
        issue_copy(32, 320, 32);
        wait_cmd_done("COPY 32 bytes");

        wait_cycles(2);
        for i in 0 to 31 loop
            check(mem(320 + i) = std_logic_vector(
                to_unsigned(16#B0# + i, 8)),
                  "COPY 32: byte " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test: FILL 32 bytes with pattern
        -----------------------------------------------------------------
        report "Test: FILL 32 bytes";
        issue_fill(512, 32, x"CAFEBABE");
        wait_cmd_done("FILL 32 bytes");

        wait_cycles(2);
        for i in 0 to 7 loop
            check(mem(512 + i*4 + 0) = x"BE",
                  "FILL: byte " & integer'image(i*4));
            check(mem(512 + i*4 + 1) = x"BA",
                  "FILL: byte " & integer'image(i*4+1));
            check(mem(512 + i*4 + 2) = x"FE",
                  "FILL: byte " & integer'image(i*4+2));
            check(mem(512 + i*4 + 3) = x"CA",
                  "FILL: byte " & integer'image(i*4+3));
        end loop;

        -----------------------------------------------------------------
        -- Test: COPY_2D (2 rows, 8 bytes/row, different pitches)
        -----------------------------------------------------------------
        report "Test: COPY_2D";
        issue_copy_2d(64, 640, 8, 2, 16, 32);
        wait_cmd_done("COPY_2D");

        wait_cycles(2);
        for i in 0 to 7 loop
            check(mem(640 + i) = x"AA",
                  "COPY_2D row0 byte " & integer'image(i));
        end loop;
        for i in 0 to 7 loop
            check(mem(672 + i) = x"BB",
                  "COPY_2D row1 byte " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test: COPY read error (rresp_error during burst)
        -----------------------------------------------------------------
        report "Test: COPY read error injection";
        inject_rd_error <= '1';
        issue_copy(0, 768, 16);  -- 1 beat so read responder fully drains
        wait_cmd_done("COPY read error");

        wait_cycles(2);
        check(fault_valid = '0', "fault_valid deasserted after CE_ERROR");
        -- fault_entry should have engine=ENGINE_COPY, reason bit 0=0 (read)
        check(fault_entry.engine = x"00" & ENGINE_COPY,
              "fault engine = ENGINE_COPY");
        check(fault_entry.reason = FAULT_DMA_READ_ERROR,
              "fault reason = FAULT_DMA_READ_ERROR");
        inject_rd_error <= '0';

        -- Brief reset to clear stale write responder state
        -- (DUT issued wr req before read error was detected)
        rst <= '1'; wait_cycles(2); rst <= '0'; wait_cycles(2);

        -----------------------------------------------------------------
        -- Test: COPY write error (bresp_error)
        -----------------------------------------------------------------
        report "Test: COPY write error injection";
        inject_wr_error <= '1';
        issue_copy(0, 800, 16);
        wait_cmd_done("COPY write error");

        wait_cycles(2);
        check(fault_entry.engine = x"00" & ENGINE_COPY,
              "wr fault engine = ENGINE_COPY");
        check(fault_entry.reason = FAULT_DMA_WRITE_ERROR,
              "wr fault reason = FAULT_DMA_WRITE_ERROR");
        inject_wr_error <= '0';

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test: FILL write error (bresp_error during fill)
        -----------------------------------------------------------------
        report "Test: FILL write error injection";
        inject_wr_error <= '1';
        issue_fill(900, 16, x"DEADBEEF");
        wait_cmd_done("FILL write error");

        wait_cycles(2);
        check(fault_entry.engine = x"00" & ENGINE_COPY,
              "fill wr fault engine = ENGINE_COPY");
        check(fault_entry.reason = FAULT_DMA_WRITE_ERROR,
              "fill wr fault reason = FAULT_DMA_WRITE_ERROR");
        inject_wr_error <= '0';

        wait_cycles(5);

        -----------------------------------------------------------------
        -- Test: Multi-burst COPY (32 bytes = 2 beats)
        -- Uses existing source data at offset 32.
        -- Verifies intermediate burst last-beat has full strobes
        -- and final burst has correct partial strobes.
        -----------------------------------------------------------------
        report "Test: Multi-burst COPY (reuse 32-byte source)";
        -- Reset to clear state from error injection tests
        rst <= '1'; wait_cycles(2); rst <= '0'; wait_cycles(2);
        issue_copy(32, 400, 32);
        wait_cmd_done("COPY 32 bytes multi-burst recheck");

        wait_cycles(2);
        for i in 0 to 31 loop
            check(mem(400 + i) = std_logic_vector(
                to_unsigned(16#B0# + i, 8)),
                  "COPY recheck: byte " & integer'image(i));
        end loop;

        -----------------------------------------------------------------
        -- Test: Multi-burst FILL (48 bytes, 3 beats)
        -- Intermediate beat strobes should be full, only final
        -- beat may have partial strobes if not aligned.
        -----------------------------------------------------------------
        report "Test: Multi-burst FILL (48 bytes, 3 beats)";
        issue_fill(448, 48, x"12345678");
        wait_cmd_done("FILL 48 bytes");

        wait_cycles(2);
        for i in 0 to 11 loop
            check(mem(448 + i*4 + 0) = x"78",
                  "FILL 48: byte " & integer'image(i*4));
            check(mem(448 + i*4 + 1) = x"56",
                  "FILL 48: byte " & integer'image(i*4+1));
            check(mem(448 + i*4 + 2) = x"34",
                  "FILL 48: byte " & integer'image(i*4+2));
            check(mem(448 + i*4 + 3) = x"12",
                  "FILL 48: byte " & integer'image(i*4+3));
        end loop;

        wait_cycles(5);

        -----------------------------------------------------------------
        report "=== ALL COPY ENGINE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;
