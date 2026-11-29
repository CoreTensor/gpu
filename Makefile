# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# gpu — GPU: command processor, SIMD shader cores, graphics pipeline.  See README.md.
# Project rules: gpu.mk; shared rules: rtl-build/mk.
# Dependencies default to the pinned submodules; override any of them
# with a live checkout, e.g. make check RTL_BUILD=../rtl-build
RTL_BUILD ?= rtl-build
COMMON    ?= common
# ordo (ISA spec, Rust) is only needed for make gen-isa / check-isa
ORDO      ?= ordo
CT_DEPS   := RTL_BUILD COMMON
ifeq ($(wildcard $(RTL_BUILD)/mk/core.mk),)
.DEFAULT_GOAL := help
setup: ; git submodule update --init
.DEFAULT: ; @echo "rtl-build not found at '$(RTL_BUILD)': run 'make setup' or pass RTL_BUILD=<dir>"; exit 1
else
include $(RTL_BUILD)/mk/core.mk
include gpu.mk
endif
