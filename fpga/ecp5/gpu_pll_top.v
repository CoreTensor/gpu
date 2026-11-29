// SPDX-FileCopyrightText: 2026 CoreTensor Inc.
// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// ECP5 PLL wrapper for GPU megatest — Yosys synthesis glue only
// PLL: 12 MHz -> 12 MHz (1:1, for clock cleanup + LOCK signal)
// f_pfd = 12/1 = 12 MHz, f_vco = 12 * 1 * 25 = 300 MHz, f_out = 300/25 = 12 MHz

module gpu_ecp5_top (
    input  wire       clk_i,
    output wire [7:0] led_o
);
    wire sys_clk;
    wire pll_lock;

    EHXPLLL #(
        .PLLRST_ENA      ("DISABLED"),
        .INTFB_WAKE      ("DISABLED"),
        .STDBY_ENABLE    ("DISABLED"),
        .DPHASE_SOURCE   ("DISABLED"),
        .OUTDIVIDER_MUXA ("DIVA"),
        .OUTDIVIDER_MUXB ("DIVB"),
        .OUTDIVIDER_MUXC ("DIVC"),
        .OUTDIVIDER_MUXD ("DIVD"),
        .CLKI_DIV        (1),
        .CLKFB_DIV       (1),
        .CLKOP_DIV       (25),
        .CLKOP_ENABLE    ("ENABLED"),
        .CLKOP_CPHASE    (24),
        .CLKOP_FPHASE    (0),
        .FEEDBK_PATH     ("CLKOP"),
        .CLKOS_ENABLE    ("DISABLED"),
        .CLKOS_DIV       (1),
        .CLKOS_CPHASE    (0),
        .CLKOS_FPHASE    (0),
        .CLKOS2_ENABLE   ("DISABLED"),
        .CLKOS2_DIV      (1),
        .CLKOS2_CPHASE   (0),
        .CLKOS2_FPHASE   (0),
        .CLKOS3_ENABLE   ("DISABLED"),
        .CLKOS3_DIV      (1),
        .CLKOS3_CPHASE   (0),
        .CLKOS3_FPHASE   (0)
    ) u_pll (
        .CLKI         (clk_i),
        .CLKFB        (sys_clk),
        .RST          (1'b0),
        .STDBY        (1'b0),
        .PLLWAKESYNC  (1'b0),
        .PHASESEL1    (1'b0),
        .PHASESEL0    (1'b0),
        .PHASEDIR     (1'b0),
        .PHASESTEP    (1'b0),
        .PHASELOADREG (1'b0),
        .ENCLKOP      (1'b1),
        .ENCLKOS      (1'b0),
        .ENCLKOS2     (1'b0),
        .ENCLKOS3     (1'b0),
        .CLKOP        (sys_clk),
        .CLKOS        (),
        .CLKOS2       (),
        .CLKOS3       (),
        .LOCK         (pll_lock),
        .INTLOCK      (),
        .REFCLK       (),
        .CLKINTFB     ()
    );

    // VHDL core (elaborated by GHDL, renamed by Yosys)
    gpu_ecp5_core u_core (
        .sys_clk  (sys_clk),
        .pll_lock (pll_lock),
        .led_o    (led_o)
    );

endmodule
