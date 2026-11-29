<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# gpu roadmap

Future work. The current architecture and the FPGA harness (configuration,
BRAM layout, LED protocol) are described in [DESIGN.md](DESIGN.md).

## FPGA bring-up (ECP5-5G EVN)

The goal is to validate GPU subsystems on hardware step by step, from compute
through to graphics with CRC-based pixel checking. The board has no display
output, only 8 LEDs.

### Decisions that constrain the remaining steps

- **Area**: 1 SM, 4 lanes, 16 registers, 4 waves, 4 KB shared memory.
- **Driver**: pure RTL harness FSM, no CPU.
- **Priority**: compute first, graphics last.
- **Display mock**: CRC32 pixel sink (`gpu_crc_pixel_sink`) on the `vid_*`
  outputs.
- **Success gate**: the remaining phases also run through `gpu_top`, not
  individual blocks.
- **COPY coverage**: copy-engine COPY (concurrent read and write channels)
  must be tested through `gpu_top`'s DMA arbiter, not the serializing
  `gpu_dma_arb_lite`; the megatest covers only FILL so far.

### Remaining steps

1. **Phase 6: hardware sign-off of the full command pipeline.**
   `gpu_megatest.vhd` already drives phases 1-5 through `gpu_top`
   (`queue_manager`, `cmd_streamer`, `compute_frontend`, `copy_engine`,
   `sm_cluster`); this build still has to be synthesized and pass on the
   board.
2. **Phase 7: fence and multi-command.** Validates `fence_unit`
   SIGNAL_FENCE / WAIT_FENCE and sequencing of several commands, including
   copy-engine COPY.
3. **Phase 8: scanout and CRC sink.** Validates `gfx_scanout`, its timing
   generator and line buffer, checked by `gpu_crc_pixel_sink`. Needs
   `G_ENABLE_GFX = true` in the harness and the scanout read-ready
   double-driver fix (BUGS.md).
4. **Megatest integration.** Add phases 7 and 8 to the existing sequential
   megatest FSM.

### Area estimates (remaining phases)

Baseline: the earlier phase 1-5 builds, whose harness drove the blocks
directly through `gpu_dma_arb_lite` rather than through `gpu_top`, used about
30-33K LUT4 and 18 DP16KD (22 MULT18X18D in the phase 4-5 builds, float
enabled) on the ECP5-85F (83K LUT4, 208 DP16KD), at Fmax 12-13 MHz against a
12 MHz target. The current `gpu_top`-based build has not been measured.

| Component | LUT4 est. | BRAM est. |
|---|---|---|
| `queue_manager` + `cmd_streamer` | 3-5K | 2 DP16KD |
| `gfx_scanout` + timing | 2-3K | 1 DP16KD |
| `gpu_crc_pixel_sink` | 0.5K | 0 |
| `fence_unit` | 0.5-1K | 0 |
| **Projected total (all phases)** | **~37-42K** | **~21-22 DP16KD** |

### Risks

1. **`gpu_top` integration (phase 6)**: the largest remaining risk. It adds
   many modules (`queue_manager`, `cmd_streamer`, doorbells, the full
   `dma_arbiter`) to the hardware build.
2. **GHDL record synthesis bugs**: worked around in `gpu_dma_arb_lite` and by
   decomposing record fields throughout the RTL; watch for new cases in
   `gpu_top`.

## Integration work

Blocks that exist but are not yet wired into `gpu_top` or `sm_cluster`
(see DESIGN.md section 1):

- VM in the data path: drive `vm_walker` requests and route engine and SM
  addresses through `vm_tlb`; take the fault ring base and size from the
  context instead of placeholders.
- Context and queue descriptor fetch from CTX_TABLE_BASE (today they are
  loaded through the `qm_load_*` sideband).
- SM: `sm_scheduler`, `sm_wave_state` reconvergence stacks (divergent
  branches currently drop the not-taken lanes), `sm_coalescer`, barrier
  release gating wave execution, descriptor-based LSU bounds.
- Graphics: primitive assembly, setup, binning, rasterizer, Hi-Z, fragment
  dispatch, attribute buffer, texture, ROP and tile buffer behind
  `gfx_frontend`; tile flush; TEX and INTERP execution and the
  vertex/fragment SREGs (VERTEX_ID through SAMPLE_MASK, which read 0) in the
  SM.
- MSI-X table writes from BAR0, graphics perf counters, `debug_trace`
  control and counter readback.
