<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# GPU ECP5 Progressive FPGA Validation Plan

## Context
GPU (`rtl/`, 48 VHDL files) has never been validated on hardware. ECP5-5G-EVN has no display output — only 8 LEDs. Goal: progressively validate GPU subsystems on FPGA, from registers to full compute to graphics with CRC-based pixel verification.

## Decisions
- **Area**: 1 SM, 4 lanes, 16 regs, 4 waves, 4KB shared mem
- **Driver**: Pure RTL harness (FSM, no CPU), like `nvme_megatest.vhd`
- **Priority**: Compute first, graphics last
- **Display mock**: CRC32 pixel sink on vid_* outputs
- **Success gate**: Megatest MUST eventually use `gpu_top` (not individual components)

---

## Progression

### Step 0: GPU Parameterization DONE
- Added generics to `sm_cluster.vhd` (G_LANES, G_WAVES, G_REGS, G_SHARED_MEM)
- Added generics to `compute_frontend.vhd` (G_LANES, G_MAX_REGS, G_SHARED_MEM)
- Added generics to `gpu_top.vhd` (G_NUM_SM, G_LANES, G_WAVES, G_REGS, G_SHARED_MEM)
  - SM1 guarded by `G_NUM_SM > 1` generate block
  - Workgroup dispatch: single SM mode (no round-robin) when G_NUM_SM=1
  - Generics wired through to compute_frontend and sm_cluster instances
- All default to package constants. `make check-gpu` passes.

### Step 1: FPGA Infrastructure DONE
New files created:
- `fpga/ecp5/gpu_megatest.vhd` — Test harness FSM + DUT wiring + BRAM + LED control
- `fpga/ecp5/gpu_dma_arb_lite.vhd` — Minimal 2-read/1-write DMA arbiter
  - Unit test: `tests/vunit/tb_gpu_dma_arb_lite.vhd` (6 tests: read A/B, write, priority A>B, priority B>write, priority read>write)
- `fpga/ecp5/gpu_crc_pixel_sink.vhd` — CRC32 over vid_pixel stream per frame
  - Unit test: `tests/vunit/tb_gpu_crc_pixel_sink.vhd` (5 tests: no pixels, 1 pixel, 4 pixels, reproducibility, different data)
- `fpga/ecp5/gpu_pll_top.v` — PLL 12->24 MHz
- `boards/ecp5/Makefile.inc` — GPU synthesis targets added

### Bug Fixes
- **PBRA encoding bug** (sm_cluster.vhd:877): Was reading predicate from `dec_ra_idx(1:0)` (ra field), should be `dec_rd_idx(1:0)` (rd field). Ordo ISA spec puts predicate in rd field for IMM18 format. Existing test passed by coincidence (both rd=0 and ra=0).

#### BRAM Layout (16KB, 0x0000-0x3FFF)
| Range | Use |
|-------|-----|
| 0x0000-0x001F | Kernel object header (32B) |
| 0x0020-0x00FF | Kernel code (up to 224B) |
| 0x0100-0x01FF | Output data buffer |
| 0x0200-0x02FF | Input data buffer |
| 0x1000-0x1FFF | Copy engine source |
| 0x2000-0x2FFF | Copy engine dest |

#### LED Protocol
- LED7: heartbeat (~0.6 Hz)
- LED6:0: current test number during run
- Knight rider sweep: ALL PASS
- All-on blink: FAIL (blink pattern shows failing test#)

### Step 2: Phase 1 -- SM ALU Smoke Test DONE
Validates: sm_cluster pipeline (fetch->decode->execute->writeback), SREG, ADDI, SHLI, ADD, STW, RET.
ECP5 FPGA ALL PASS (knight rider sweep). Fmax 12.62/11.52 MHz, LUT4 32603 (38%), DP16KD 18.

Key bugs fixed:
- **LSU bounds check**: lsu_req_size read rB (overlaps imm12 for STW/LDW), decoded r0=0, `0>=0` faulted. Fix: size=all-ones.
- **Store data wrong**: lsu_req_wdata used rf_rd_data_a (address rA) instead of rd (store data). Fix: ST_DECODE reads rd on port B for STW/STB/STH.
- **Combinational dividers**: compute_frontend had 4 runtime 32-bit `/` operators (138ns critical path). Replaced with sequential restoring divider FSM (16 cycles each).
- **PLL constraint**: nextpnr derives clock from PLL config, not --freq. Changed PLL to 12→12 MHz (1:1).

### Step 3: Phase 2 -- Memory Load/Store DONE
Validates: LDW, STW through LSU + DMA coalescer.
Pre-load input: `{10, 20, 30, 40}`. Verify output: `{52, 62, 72, 82}`.
Passed on same bitstream as Phase 1 (NUM_PHASES=2, knight rider confirmed).

### Step 4: Phase 3 -- Predicate + Branch DONE
Validates: CMP.LT, PBRA (uniform all-taken + all-fall), BRA unconditional.
No divergence tested (sm_cluster lacks reconvergence stack wiring).
Verify: `{150, 150, 150, 150}` (all-taken path → r2=100, then all-fall path → r2+=50).
Passed on ECP5 FPGA. Fmax 12.83/11.85 MHz, LUT4 32622 (39%), DP16KD 18.

### Step 5: Phase 4 -- Shared Memory + Barrier DONE
Validates: STSW, LDSW, BAR_WG.
Verify: `{1, 0, 3, 2}`.
Passed on ECP5 FPGA. LUT4 30373 (36%), DP16KD 18, MULT18X18D 22.

Key bug fixed:
- **STSW port B register read**: STSW is IMM12 format (like STW), so rB field (bits 25:20) overlaps imm12. ST_DECODE was reading rB on port B for STSW, getting r0 (=0) instead of rd (store data). Fix: added ISA_STSW to port B fix alongside ISA_STW/STB/STH.

### Step 6: Phase 5 -- Copy Engine DONE
Validates: copy_engine FILL operation.
COPY not tested: serializing arbiter (gpu_dma_arb_lite) can't support copy_engine's
concurrent read+write channels. Will test COPY when moving to gpu_top (proper arbiter).
Passed on ECP5 FPGA. Fmax 13.05/11.96 MHz, LUT4 30901 (36%), DP16KD 18, MULT18X18D 22.

New infrastructure:
- `copy_engine.vhd` added to synthesis source list
- DMA write mux: `is_copy_phase` selects between sm_cluster and copy_engine
- `verify_base` signal: flexible verify address (0x100 for compute, 0x1000 for FILL)
- FSM states: ST_COPY_CMD, ST_COPY_WAIT

Key bug fixed:
- **copy_engine burst_bytes_total multiply width**: `resize(burst_v, 32) * to_unsigned(AXI_BEAT_BYTES, 32)` produces 64-bit result, doesn't fit 32-bit signal. GHDL simulation allowed it, GHDL synthesis rejected. Fix: multiply at natural width (9×9=18 bits), resize to 32.

Test: FILL 16 bytes at 0x1000 with pattern 0xDEADBEEF.
Verify: {0xDEADBEEF, 0xDEADBEEF, 0xDEADBEEF, 0xDEADBEEF}.

### Step 7: Phase 6 -- Full Command Pipeline (gpu_top integration)
Validates: queue_manager + cmd_streamer + compute_frontend + sm_cluster through gpu_top.
Harness writes DISPATCH to ring buffer, asserts doorbell, verifies kernel output.
**This is the gpu_top integration step.**

### Step 8: Phase 7 -- Fence + Multi-Command
Validates: fence_unit signal/wait, multi-command sequencing.

### Step 9: Phase 8 -- Graphics Scanout + CRC Sink
Validates: gfx_scanout + timing + linebuf + CRC pixel sink.

### Step 10: Megatest Integration
Combine phases into single sequential megatest FSM using gpu_top.

---

## Synthesis History (ECP5-85F: 83K LUT4, 208 DP16KD)

| Phase | Fmax (MHz) | LUT4 | DP16KD | MULT18X18D |
|-------|-----------|------|--------|------------|
| 1: ALU Smoke | 12.62/11.52 | 32603 (38%) | 18 | — |
| 2: Memory LD/ST | (same bitstream as Phase 1) | — | — | — |
| 3: Predicate+Branch | 12.83/11.85 | 32622 (39%) | 18 | — |
| 4: Shared Mem+Barrier | —/— | 30373 (36%) | 18 | 22 |
| 5: Copy Engine FILL | 13.05/11.96 | 30901 (36%) | 18 | 22 |

Area is stable ~30-33K LUT4, well within 83K budget. Float enabled (G_ENABLE_FLOAT=true).
Fmax stable ~12-13 MHz at 12 MHz target. DP16KD steady at 18 (BRAM + shared mem).

## Area Estimates (remaining phases)

| Component | LUT4 est. | BRAM est. |
|-----------|-----------|-----------|
| queue_manager + cmd_streamer | 3-5K | 2 DP16KD |
| gfx_scanout + timing | 2-3K | 1 DP16KD |
| gpu_crc_pixel_sink | 0.5K | 0 |
| fence_unit | 0.5-1K | 0 |
| **Projected total (all phases)** | **~37-42K** | **~21-22 DP16KD** |

## All Bug Fixes

| Phase | Bug | Root Cause | Fix |
|-------|-----|-----------|-----|
| 0 | PBRA encoding | Predicate read from ra field, should be rd (IMM18 format) | `dec_rd_idx(1:0)` |
| 1 | LSU bounds check | rB overlaps imm12, decoded r0=0, `0>=0` faulted | size=all-ones |
| 1 | Store data wrong | lsu_req_wdata used rf_rd_data_a (address) not rd (data) | ST_DECODE reads rd on port B |
| 1 | Combinational dividers | 4 runtime 32-bit `/` in compute_frontend (138ns) | Sequential restoring divider FSM |
| 1 | PLL constraint | nextpnr derives clock from PLL config, not --freq | PLL 12→12 MHz (1:1) |
| 4 | STSW port B read | IMM12 format: rB field overlaps imm12, read r0 not rd | Added ISA_STSW to port B fix |
| 5 | burst_bytes_total width | 32×32 multiply → 64-bit, GHDL synth rejects | 9×9 multiply, resize to 32 |

## Risks

1. ~~**sm_alu float area**~~: RESOLVED — 4-lane float fits fine, ~30K LUT4 total with G_ENABLE_FLOAT=true.
2. **GHDL record synthesis bugs**: Workaround applied in gpu_dma_arb_lite. Watch for gpu_top.
3. ~~**Shared mem BRAM inference**~~: RESOLVED — inferred to DP16KD successfully.
4. ~~**exec_mask width**~~: RESOLVED — no phantom logic observed, synthesis clean.
5. ~~**Synthesis time**~~: RESOLVED — ~8 min in Docker, well within expectations.
6. **gpu_top integration (Step 7)**: Largest remaining risk. Many new modules (queue_manager, cmd_streamer, doorbells). May need DMA arbiter upgrade for copy_engine COPY support.
