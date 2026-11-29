-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_axi_dma_pkg.vhd
-- Standard: VHDL-2008
-- Unit tests for axi_dma_pkg utility functions:
--   compute_wstrb(), burst_page_limit(), bytes_to_beats()

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi_dma_pkg.all;

entity tb_axi_dma_pkg is
end entity tb_axi_dma_pkg;

architecture sim of tb_axi_dma_pkg is

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    main : process
        variable strb : std_logic_vector(15 downto 0);
        variable beats : unsigned(31 downto 0);
        variable burst : unsigned(8 downto 0);
        variable addr  : unsigned(63 downto 0);
    begin

        ---------------------------------------------------------------
        -- compute_wstrb tests
        ---------------------------------------------------------------
        report "Test: compute_wstrb";

        -- 0 remaining → full beat (all ones)
        strb := compute_wstrb(to_unsigned(0, 16));
        check(strb = x"FFFF", "wstrb(0) = FFFF");

        -- 16 remaining → full beat
        strb := compute_wstrb(to_unsigned(16, 16));
        check(strb = x"FFFF", "wstrb(16) = FFFF");

        -- 1 byte → only byte 0
        strb := compute_wstrb(to_unsigned(1, 16));
        check(strb = x"0001", "wstrb(1) = 0001");

        -- 2 bytes
        strb := compute_wstrb(to_unsigned(2, 16));
        check(strb = x"0003", "wstrb(2) = 0003");

        -- 4 bytes → dword
        strb := compute_wstrb(to_unsigned(4, 16));
        check(strb = x"000F", "wstrb(4) = 000F");

        -- 8 bytes
        strb := compute_wstrb(to_unsigned(8, 16));
        check(strb = x"00FF", "wstrb(8) = 00FF");

        -- 15 bytes → all but last byte
        strb := compute_wstrb(to_unsigned(15, 16));
        check(strb = x"7FFF", "wstrb(15) = 7FFF");

        -- 32 bytes → full beat (>= 16 treated as full)
        strb := compute_wstrb(to_unsigned(32, 16));
        check(strb = x"FFFF", "wstrb(32) = FFFF");

        ---------------------------------------------------------------
        -- bytes_to_beats tests
        ---------------------------------------------------------------
        report "Test: bytes_to_beats";

        -- 0 bytes → 1 beat (clamped min)
        beats := bytes_to_beats(to_unsigned(0, 32));
        check(beats = 1, "beats(0) = 1");

        -- 1 byte → 1 beat
        beats := bytes_to_beats(to_unsigned(1, 32));
        check(beats = 1, "beats(1) = 1");

        -- 15 bytes → 1 beat
        beats := bytes_to_beats(to_unsigned(15, 32));
        check(beats = 1, "beats(15) = 1");

        -- 16 bytes → 1 beat (exact)
        beats := bytes_to_beats(to_unsigned(16, 32));
        check(beats = 1, "beats(16) = 1");

        -- 17 bytes → 2 beats
        beats := bytes_to_beats(to_unsigned(17, 32));
        check(beats = 2, "beats(17) = 2");

        -- 32 bytes → 2 beats (exact)
        beats := bytes_to_beats(to_unsigned(32, 32));
        check(beats = 2, "beats(32) = 2");

        -- 4096 bytes → 256 beats (full 4KB page)
        beats := bytes_to_beats(to_unsigned(4096, 32));
        check(beats = 256, "beats(4096) = 256");

        -- 4097 bytes → 257 beats
        beats := bytes_to_beats(to_unsigned(4097, 32));
        check(beats = 257, "beats(4097) = 257");

        ---------------------------------------------------------------
        -- burst_page_limit tests
        ---------------------------------------------------------------
        report "Test: burst_page_limit";

        -- Page-aligned address, 4 beats remaining, max_burst=256
        addr := to_unsigned(0, 64);
        burst := burst_page_limit(addr,
            to_unsigned(4, 9), to_unsigned(4096, 64), 256);
        check(burst = 4, "page_limit(0, 4, 4K, 256) = 4");

        -- Page-aligned, 300 beats → capped by max_burst=256
        burst := burst_page_limit(addr,
            to_unsigned(300, 9), to_unsigned(4096, 64), 256);
        check(burst = 256, "page_limit(0, 300, 4K, 256) = 256");

        -- Address near page boundary: 0xFF0 = 4080 → 16 bytes to 4K = 1 beat
        addr := to_unsigned(16#FF0#, 64);
        burst := burst_page_limit(addr,
            to_unsigned(10, 9), to_unsigned(4096, 64), 256);
        check(burst = 1, "page_limit(0xFF0, 10, 4K, 256) = 1");

        -- Address at 0xFC0 = 4032 → 64 bytes to 4K = 4 beats
        addr := to_unsigned(16#FC0#, 64);
        burst := burst_page_limit(addr,
            to_unsigned(100, 9), to_unsigned(4096, 64), 256);
        check(burst = 4, "page_limit(0xFC0, 100, 4K, 256) = 4");

        -- Address at 0x800 = 2048 → 2048 bytes to 4K = 128 beats
        addr := to_unsigned(16#800#, 64);
        burst := burst_page_limit(addr,
            to_unsigned(200, 9), to_unsigned(4096, 64), 256);
        check(burst = 128, "page_limit(0x800, 200, 4K, 256) = 128");

        -- Small max_burst=16
        addr := to_unsigned(0, 64);
        burst := burst_page_limit(addr,
            to_unsigned(100, 9), to_unsigned(4096, 64), 16);
        check(burst = 16, "page_limit(0, 100, 4K, 16) = 16");

        -- Remain=1 beat → always 1
        addr := to_unsigned(0, 64);
        burst := burst_page_limit(addr,
            to_unsigned(1, 9), to_unsigned(4096, 64), 256);
        check(burst = 1, "page_limit(0, 1, 4K, 256) = 1");

        -- Remain=0 beats → clamped to 1 (minimum)
        addr := to_unsigned(0, 64);
        burst := burst_page_limit(addr,
            to_unsigned(0, 9), to_unsigned(4096, 64), 256);
        check(burst = 1, "page_limit(0, 0, 4K, 256) = 1 [min clamp]");

        -- Non-aligned address exactly on page boundary (0x1000)
        addr := to_unsigned(16#1000#, 64);
        burst := burst_page_limit(addr,
            to_unsigned(256, 9), to_unsigned(4096, 64), 256);
        check(burst = 256, "page_limit(0x1000, 256, 4K, 256) = 256 [page-aligned]");

        ---------------------------------------------------------------
        report "=== ALL AXI DMA PKG TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;
