# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# gpu FPGA targets for the Lattice ECP5-5G Evaluation Board.
# Extracted from g6 boards/ecp5/Makefile.inc.  Shared board files
# (constraints, common PLL wrappers, scripts) come from
# $(ECP5_BOARD) = rtl-build/boards/ecp5; this core's tops,
# firmware and PLLs live in $(ECP5) = fpga/ecp5.

ECP5 := fpga/ecp5
include $(RTL_BUILD_DIR)/mk/ecp5.mk

# ---------------------------------------------------------------------------
# GPU Compute Megatest (progressive FPGA validation)
# Usage:
#   make docker-gpu-test-ecp5              — Synth GPU megatest in Docker
#   make program-gpu-test                  — Program FPGA
#   make gpu-test                          — Synth + program
# ---------------------------------------------------------------------------
GPU_MEGATEST_DEPS := $(COMMON_DIR)/rtl/axi4lite_pkg.vhd \
    $(COMMON_DIR)/rtl/dma_arbiter.vhd \
    $(COMMON_DIR)/rtl/msix_engine.vhd \
    $(COMMON_DIR)/rtl/pci_cfg_msix.vhd

GPU_TEST_SRCS := $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd \
    $(COMMON_DIR)/rtl/axi_dma_pkg.vhd \
    $(GPU_MEGATEST_DEPS) \
    $(GPU_PKGS) $(GPU_RTL) $(GPU_FPGA_HELPERS) \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd \
    fpga/ecp5/gpu_megatest.vhd

GPU_TEST_ABS := $(abspath $(GPU_TEST_SRCS))

gpu-test-ecp5: $(ECP5)/gpu_test.bit

$(ECP5)/gpu_test.json: $(GPU_TEST_SRCS) $(ECP5)/gpu_pll_top.v
	cd $(ECP5) && $(ECP5_GHDL_PFX) yosys -m ghdl -p \
	  "ghdl --std=08 $(GPU_TEST_ABS) -e gpu_megatest; \
	   rename gpu_megatest gpu_ecp5_core; \
	   read_verilog gpu_pll_top.v; \
	   hierarchy -top gpu_ecp5_top; \
	   synth_ecp5 -top gpu_ecp5_top -run begin:coarse; \
	   proc; flatten; tribuf -logic; deminout; \
	   opt_expr; opt_clean; check; opt; \
	   fsm; opt; wreduce; peepopt; opt_clean; \
	   techmap -map +/cmp2lut.v -D LUT_WIDTH=4; \
	   opt_expr; opt_clean; \
	   wreduce t:\$$mul; \
	   techmap -map +/mul2dsp.v -D DSP_A_MAXWIDTH=18 -D DSP_B_MAXWIDTH=18 -D DSP_A_MINWIDTH=2 -D DSP_B_MINWIDTH=2 -D DSP_Y_MINWIDTH=11 -D DSP_NAME=\$$__MUL18X18; \
	   chtype -set \$$mul t:\$$__soft_mul; \
	   techmap -map +/ecp5/dsp_map.v; opt_expr -fine; wreduce; \
	   select a:mul2dsp; setattr -unset mul2dsp; opt_clean; select -clear; \
	   alumacc; opt; memory -nomap; opt_clean; \
	   synth_ecp5 -top gpu_ecp5_top -run map_ram:check; \
	   hierarchy -check; stat; check -noinit; blackbox =A:whitebox; \
	   delete t:\$$assert; \
	   write_json gpu_test.json"

$(ECP5)/gpu_test.config: $(ECP5)/gpu_test.json $(ECP5_BOARD)/ecp5_evn.lpf
	nextpnr-ecp5 $(ECP5_DEV) --package $(ECP5_PKG) \
	  --freq 12 --seed 7 --timing-allow-fail \
	  --json $< --lpf $(ECP5_BOARD)/ecp5_evn.lpf --textcfg $@

$(ECP5)/gpu_test.bit: $(ECP5)/gpu_test.config
	ecppack $< $@

program-gpu-test: $(ECP5)/gpu_test.bit
	openFPGALoader -b $(ECP5_BRD) $<

docker-gpu-test-ecp5:
	$(ECP5_DOCKER_RUN) make gpu-test-ecp5 $(ECP5_DOCKER_VARS)

# Convenience: synth + program
gpu-test:
	$(MAKE) docker-gpu-test-ecp5
	$(MAKE) program-gpu-test
