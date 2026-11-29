<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# gpu

A programmable GPU in VHDL-2008: PCIe function with BAR0 MMIO, doorbells
and MSI-X; queue manager and command streamers (compute, copy, graphics
engines); GPU virtual memory (TLB + 4-level page walker) with a fault ring;
a streaming-multiprocessor (SM) cluster executing SIMD waves with
predication, divergence/reconvergence, shared memory, barriers and atomics;
and a tile-based graphics pipeline (binning, rasterization, Hi-Z, texture
sampling, ROP, scanout).

The instruction set, command packets, hardware structures and register map
are defined by the [ordo](https://github.com/CoreTensor/ordo) ISA
specification, pinned here as the `ordo` submodule. `rtl/gpu_isa_pkg.vhd`,
`rtl/gpu_types_gen_pkg.vhd` and `rtl/gpu_hw_pkg.vhd` are generated from it by
`ordo-isatool` and committed, so building the RTL needs no Rust; `make
gen-isa` regenerates them after an ordo pin update and `make check-isa` (part
of `make check`, skipped when cargo or the ordo checkout is absent) fails if
they drift.

## Documentation

- [DESIGN.md](DESIGN.md): architecture, command formats, register map, and
  the ECP5 FPGA harness
- [ROADMAP.md](ROADMAP.md): remaining FPGA bring-up steps, area estimates,
  risks, and integration work
- [CONTRIBUTING.md](CONTRIBUTING.md): where issues and changes go, workflow

## Blocks (`rtl/`)

| Area | Files | Purpose |
|---|---|---|
| Top | `gpu_top.vhd` | Integrates PCIe config, BAR0, MSI-X, doorbells, queue manager, 3 command streamers, fence, copy, compute and graphics front ends, VM, SM cluster, DMA arbitration |
| Packages | `gpu_isa_pkg.vhd`, `gpu_hw_pkg.vhd`, `gpu_types_gen_pkg.vhd` (ordo-generated); `gpu_pkg.vhd`, `gpu_types_pkg.vhd`, `gpu_gfx_pkg.vhd`, `pci_gpu_pkg.vhd` | ISA opcodes/enums, hardware constants and structures; implementation constants and records; graphics types; PCIe IDs/BARs |
| Host interface | `bar0_mmio.vhd`, `gpu_doorbells.vhd`, `queue_manager.vhd` | BAR0 register file (AXI4-Lite), 32 doorbell slots, queue contexts with per-engine round-robin |
| Command processing | `cmd_streamer.vhd`, `cmd_decoder.vhd`, `fence_unit.vhd`, `copy_engine.vhd` | Ring fetch via DMA, header decode, indirect-buffer call/return; fence signal/wait; 1D/2D copy and fill with 4 KB splitting |
| Compute | `compute_frontend.vhd` | DISPATCH: fetch/validate kernel object header, generate workgroups |
| Virtual memory | `vm_tlb.vhd`, `vm_walker.vhd`, `fault_ring_writer.vhd` | Fully associative TLB, 4-level page walker, fault entries to a ring in memory |
| SM cluster | `sm_cluster.vhd`, `sm_scheduler.vhd`, `sm_wave_state.vhd`, `sm_regfile.vhd`, `sm_decode.vhd`, `sm_alu.vhd`, `sm_predicate.vhd`, `sm_lsu.vhd`, `sm_coalescer.vhd`, `sm_sharedmem.vhd`, `sm_barrier.vhd`, `sm_atomics.vhd` | Wave scheduling, register file, decoder, integer/float SIMD ALU, predicates and SREGs, load/store, 16 KB shared memory, barriers, atomics; `sm_wave_state` (reconvergence stacks) and `sm_coalescer` exist and are unit-tested but are not yet wired into `sm_cluster` (see ROADMAP.md) |
| Graphics | `gfx_frontend.vhd`, `gfx_vertex_dispatch.vhd`, `gfx_prim_assembly.vhd`, `gfx_tri_setup.vhd`, `gfx_tile_binner.vhd`, `gfx_tile_ctrl.vhd`, `gfx_rasterizer.vhd`, `gfx_hiz.vhd`, `gfx_frag_dispatch.vhd`, `gfx_attr_buffer.vhd`, `gfx_tex_unit.vhd`, `gfx_tex_cache.vhd`, `gfx_rop.vhd`, `gfx_tile_buffer.vhd` | Render passes and draws, vertex waves, triangle setup and culling, 16x16 tile binning, edge-function rasterizer, Hi-Z, fragment quads to SM waves, varyings, texture sampling and cache, depth/blend ROP, tile buffer |
| Scanout | `gfx_scanout.vhd`, `gfx_scanout_timing.vhd`, `gfx_scanout_linebuf.vhd` | Display timing generator, CDC line buffer, DMA reader |
| Debug | `debug_trace.vhd` | Trace ring writer and performance counters |

## Tests and FPGA

| Path | Purpose |
|---|---|
| `tests/vunit/` | 61 self-checking testbenches: every block, PCIe config, `gpu_top` pipelines, end-to-end compute kernels (ALU ops, atomics, memory widths, predication/shared memory), graphics |
| `fpga/ecp5/gpu_megatest.vhd` | ECP5 megatest: `gpu_top` (graphics disabled) driven through the full command pipeline, results checked by LEDs |
| `fpga/ecp5/gpu_crc_pixel_sink.vhd`, `gpu_dma_arb_lite.vhd` | FPGA helpers (pixel CRC sink, lite DMA arbiter); currently instantiated only by their own unit tests |
| `fpga/ecp5/gpu_pll_top.v`, `ecp5.mk` | PLL wrapper and synthesis targets |

`sources.mk` exports `GPU_PKGS`, `GPU_RTL` and `GPU_FPGA_HELPERS` (compile
order, prefixed with `$(GPU_DIR)`). Dependencies: `common` (AXI, DMA
arbiter, MSI-X engine, `pci_cfg_msix`).

## Quick start

```sh
git clone https://github.com/CoreTensor/gpu.git
cd gpu
make setup        # pinned submodules
make check        # lint (--warn-error) + 61 unit testbenches + check-isa
make unit-test MODULE=gpu_e2e_alu_ops
```

Live dependency checkouts: `make check RTL_BUILD=../rtl-build COMMON=../common`.

FPGA (ECP5-5G EVN, Docker): `make docker-gpu-test-ecp5`, then
`make program-gpu-test`. The FPGA build uses reduced generics (1 SM, 4
lanes); see [DESIGN.md](DESIGN.md).

## Validation status

- Simulation (GHDL): 61/61 testbenches pass.
- FPGA: phased bring-up on the ECP5-5G EVN per [ROADMAP.md](ROADMAP.md) (full
  command pipeline, phase 6).
- Not silicon-validated.

## License

Copyright 2026 CoreTensor Inc.

This source describes Open Hardware and is licensed under the CERN-OHL-S v2
(CERN Open Hardware Licence Version 2 - Strongly Reciprocal). You may
redistribute and modify this source and make products using it under the
terms of the CERN-OHL-S v2 (https://cern.ch/cern-ohl). This source is
distributed WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF
MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A PARTICULAR PURPOSE.
Please see the CERN-OHL-S v2 for applicable conditions.

Source location: https://github.com/CoreTensor/gpu

CoreTensor Inc. also offers alternative commercial licensing for
proprietary integration.

See [LICENSE](LICENSE).
