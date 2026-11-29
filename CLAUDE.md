<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# CLAUDE.md

## Project Overview

gpu: GPU (command processor, VM, SIMD SM cluster, tile-based graphics pipeline, scanout) implementing the ordo ISA. See README.md; architecture in DESIGN.md, future work in ROADMAP.md.

**Language constraint:** VHDL-2008 only (Verilog only for ECP5 PLL wrappers).

## Layout

```
rtl/            synthesizable sources
tests/vunit/    tb_<module>.vhd testbenches (auto-discovered), skip lists in tests/skip.mk
fpga/ecp5/      ECP5 test harnesses and ecp5.mk targets
sources.mk      compile-order manifest (GPU_PKGS, GPU_RTL, GPU_FPGA_HELPERS)
gpu.mk        project rules; Makefile: thin entry point
rtl-build/ common/ ordo/   pinned submodules (ordo: ISA spec, only for gen-isa/check-isa)
```

## Build

```bash
make check                              # lint (--warn-error) + unit tests
make unit-test MODULE=gpu_e2e_alu_ops       # one testbench
make check RTL_BUILD=../rtl-build COMMON=../common   # live dependency checkouts
```

## ISA packages

`rtl/gpu_isa_pkg.vhd`, `rtl/gpu_types_gen_pkg.vhd` and `rtl/gpu_hw_pkg.vhd`
are generated from ordo and committed: never hand-edit them; change ordo,
bump the pin, `make gen-isa`. ordo is the source of truth for the ISA and
hardware structures; RTL-internal records use names that do not collide
(e.g. `pb_param_hdr_t` vs the spec's `pb_header_t`).

## ECP5 FPGA

Always synthesize in Docker (`make docker-gpu-test-ecp5 ...`, see `fpga/ecp5/ecp5.mk`);
run long synthesis in the background and poll every 60s
(`docker logs --tail 5 <id>`). After synthesis report Fmax/LUTs/FFs/BRAMs,
the bitstream path and its SHA256.

## Policies

- Known bugs are listed in BUGS.md. Record a bug you find but do not fix
  there; the commit that fixes a bug deletes its entry.
- If the test is correct, fix the RTL. Run `make check` before committing.
- Generic build changes go to rtl-build; shared packages to common.
- New files carry the SPDX header (copyright CoreTensor Inc.,
  license CERN-OHL-S-2.0).
