# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# GPU test discovery
# Auto-discover GPU tests from tests/vunit/

GPU_TESTS_ALL := $(patsubst tests/vunit/tb_%.vhd,%,$(wildcard tests/vunit/tb_*.vhd))
GPU_TESTS_ENABLED := $(filter-out $(BROKEN_GPU) $(QUIRKS_GPU),$(GPU_TESTS_ALL))
