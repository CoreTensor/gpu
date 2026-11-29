# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# GPU build and test rules

CT_GROUP := gpu

-include $(COMMON)/sources.mk
include sources.mk
include tests/skip.mk
include tests/tests.mk

GPU_VHDL_ALL := $(COMMON_PKGS) $(PCI_PKGS) $(PCI_RTL) $(GPU_PKGS) $(GPU_RTL) $(GPU_FPGA_HELPERS)

$(eval $(call GROUP_RULES,gpu,GPU,tests))

include fpga/ecp5/ecp5.mk
include isa.mk

check: check-gpu check-isa
lint: lint-gpu
analyze: analyze-gpu
unit-tests: unit-tests-gpu

clean: clean-work clean-ecp5-board
	rm -f $(ECP5)/gpu_test.json $(ECP5)/gpu_test.config $(ECP5)/gpu_test.bit
	rm -f $(ECP5)/*.cf $(ECP5)/*.o

help::
	@echo "gpu targets:"
	@echo "  check                       Lint (--warn-error) + unit tests"
	@echo "  lint                        Lint only"
	@echo "  unit-tests                  Unit tests only"
	@echo "  docker-gpu-test-ecp5        Synthesize the GPU megatest (Docker)"
	@echo "  program-gpu-test            Program the FPGA"
	@echo "  gpu-test                    Synthesize + program"
	@echo ""

.PHONY: check lint analyze unit-tests clean
