<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix.

## Scanout read-ready has two drivers

- **Cause:** in `rtl/gpu_top.vhd`, `arb_rd_data_rdy` is assigned by an
  aggregate (line 1455, `RD_CH_COPY_ENG => copy_rd_data_rdy, others => '1'`)
  and element `RD_CH_SCANOUT` is also driven by `gfx_scanout`'s
  `dma_rd_data_rdy` port (line 1249), so it resolves to 'X' whenever scanout
  drives '0' (with `G_ENABLE_GFX=true`).

## Vertex shaders start at twice the shader address

- **Cause:** `rtl/gfx_vertex_dispatch.vhd` sets both `kernel_addr <= vs_addr`
  (line 108) and `entry_pc <= vs_addr(31 downto 0)` (line 116);
  `rtl/sm_cluster.vhd` starts waves at `kernel_addr + entry_pc` (line 701).

## MSI-X table overlaps the scanout registers

- **Cause:** `rtl/gpu_top.vhd` configures `pci_cfg_msix` with the MSI-X table
  at BAR0 0x2000 and the PBA at 0x3000 (lines 916-917), but
  `rtl/bar0_mmio.vhd` decodes the scanout registers at 0x2000-0x201C
  (lines 202-209, 246-253). MSI-X table writes are also not wired
  (`msi_tbl_wr_en` tied '0'), and `rtl/pci_gpu_pkg.vhd`
  `GPU_MSIX_TABLE_SIZE` (4, line 71) does not match the 6 vectors used.

## Queue manager releases the wrong queue

- **Cause:** in `rtl/queue_manager.vhd`, once a grant is accepted
  `gfxc_grant_r` drops and the round-robin search (line 193) runs while the
  streamer is still working; another eligible queue of the same class
  overwrites `gfxc_granted_qid` (line 205). The release (line 187) then
  clears busy and writes rptr on that queue, and the original queue stays
  busy forever. Same for ASYNC_C and COPY. Needs two active queues of one
  class.

## Shared engines acknowledge the wrong streamer

- **Cause:** the routing process in `rtl/gpu_top.vhd` (line 564) re-selects
  every cycle, with GFXC over ASYNC_C (lines 682, 694) and over COPY
  (line 735). `fence_unit` (line 135) and `compute_frontend` (line 249)
  latch a command only when idle and pulse `cmd_ready` when it completes.
  If GFXC presents a fence or DISPATCH while one from another streamer is in
  progress, the completion pulse is routed to GFXC: GFXC's command retires
  without executing and the other streamer's command executes again.

## Fence WAIT on one streamer blocks a SIGNAL on another

- **Cause:** one `fence_unit` serves all streamers and holds the command
  while polling (`rtl/fence_unit.vhd` lines 228-246). A WAIT_FENCE with poll
  limit 0 on GFXC waiting for a SIGNAL_FENCE queued on COPY deadlocks.

## Command streamer hangs on full IB stack or len_dw = 0

- **Cause:** in `rtl/cmd_streamer.vhd`, `CS_IB_PUSH` with
  `ib_depth = GPU_IB_STACK_DEPTH` returns to `CS_FETCH_HDR` without advancing
  rptr (line 385), so it re-reads the same INDIRECT_BUFFER forever. A header
  with `len_dw = 0` advances rptr by 0 in `CS_DISPATCH` / `CS_NOP_DONE`
  (lines 353, 361) and repeats the command forever.

## Command streamer assumes byte-shifted read data

- **Cause:** `rtl/cmd_streamer.vhd` fetches at `ring_base + rptr` and always
  takes the header from `data(31 downto 0)` (line 263). rptr is unaligned
  after any command whose `len_dw` is not a multiple of 4 (e.g. DISPATCH,
  9 DWORDs). This works only with a slave that returns bytes starting at the
  requested address (`eth_bram_axi_slave` does); a standard AXI slave puts
  them on the address's byte lanes, which is what `fence_unit` and
  `vm_walker` assume.

## Workgroups with more waves than the SM has

- **Cause:** `rtl/compute_frontend.vhd` caps waves at 15 (line 382) without
  checking `G_WAVES` or faulting. With `G_WAVES=4` (FPGA build) a group of
  more than 16 threads indexes past the wave arrays in `rtl/sm_cluster.vhd`
  `ST_INIT_WAVES` (line 701); groups needing more than 15 waves silently run
  only 15.

## SREG thread IDs ignore the wave index

- **Cause:** `rtl/sm_predicate.vhd` returns LOCAL_X = lane (line 202) and
  GLOBAL_X = `wg_id_x*group_x + lane` (line 214) with no wave input, and
  LOCAL_Y/Z = 0. In a workgroup of more than `G_LANES` threads (or with
  group_y/z > 1), every wave sees the same thread IDs.

## BAR_WG does not synchronize

- **Cause:** `rtl/sm_cluster.vhd` treats BAR_WG as a write-back no-op
  (line 842) and never uses `bar_release_valid`; waves run one at a time to
  RET, so a multi-wave workgroup's barrier orders nothing.

## Float ops hang with G_ENABLE_FLOAT = false

- **Cause:** `rtl/sm_alu.vhd` ties `float_done` to '0' (line 912), but
  `rtl/sm_cluster.vhd` still sends float opcodes to `ST_FLOAT_WAIT`
  (lines 885, 1040) with no fault. No current instantiation disables float.

## Shared memory address not bounded by MEM_SIZE

- **Cause:** `rtl/sm_sharedmem.vhd` always takes address bits 13:2
  (line 146) into `bram_addr`, whose range is `0 to NUM_WORDS - 1`
  (line 52). With 4 KB (FPGA build) addresses of 4 KB and up are out of
  range; there is no mask or fault.

## Faults are dropped

- **Cause:** `rtl/fault_ring_writer.vhd` samples `fault_valid` only in
  `FRW_IDLE` (lines 112-116), so one-cycle fault pulses arriving while it
  writes are lost; the priority mux in `rtl/gpu_top.vhd` (line 818) also
  drops all but one simultaneous fault.

## Faults are tagged with the wrong engine

- **Cause:** the fault mux in `rtl/gpu_top.vhd` tags fence, compute, graphics
  and SM faults `ENGINE_GFXC` (lines 830-854) and leaves walker faults at 0
  (also GFXC), regardless of which streamer issued the command.

## Legacy irq is a pulse

- **Cause:** `rtl/gpu_top.vhd` builds `irq` / `irq_pending` (lines 414-416)
  from the one-cycle engine pulses ANDed with INTR_ENABLE, not from the
  sticky INTR_STATUS register in `bar0_mmio`.

## INTR_STATUS write-1-to-clear drops a coincident interrupt

- **Cause:** in `rtl/bar0_mmio.vhd` the W1C write (line 198) overrides the
  same-cycle `reg_intr_status <= reg_intr_status or intr_status_in`
  (line 162), so an interrupt pulse in that cycle is lost.

## Scanout DMA overruns the line buffers

- **Cause:** `rtl/gfx_scanout.vhd` `DMA_NEXT_LINE` (line 392) moves to the
  next of three line buffers (line 404) without waiting for the pixel side
  to release one, so a core clock faster than the pixel rate overwrites
  lines not yet displayed.

## Scanout h_active = 2048 fetches nothing

- **Cause:** `rtl/gfx_scanout.vhd` `compute_burst_len` resizes
  `(h_active + 3) / 4` to 9 bits (line 126); 2048 pixels (the line buffer
  maximum) wraps to 0 beats.

## SCANOUT_STATUS not implemented

- **Cause:** `gpu_hw_pkg` defines `MMIO_SCANOUT_STATUS` (0x2020) but
  `rtl/bar0_mmio.vhd` does not decode it; it reads as 0.

## DEVICE_CAPS always reports 2 SMs

- **Cause:** `rtl/gpu_pkg.vhd` hard-codes the SM count field to 2 (line 23)
  and `rtl/bar0_mmio.vhd` returns it (line 236) regardless of `G_NUM_SM`
  (the FPGA build uses 1).

## Suspected (found by code reading, not yet confirmed)

- **cmd_streamer:** `engine_match`/`valid_opcode` from `cmd_decoder` are
  ignored and the streamer has no fault output, so bad headers are never
  reported (`FAULT_ILLEGAL_PACKET`); `gpu_top` silently drops unknown or
  misrouted opcodes.
- **Interrupts:** CMD_DONE fires when `compute_frontend` has handed out all
  workgroups (or faulted), not when the SMs finish the work.
- **Every DRAW may dispatch its vertex waves twice** (from a cycle-by-cycle
  trace; `tb_gfx_frontend` exits on `cmd_ready` and would not see it):
  in `rtl/gfx_frontend.vhd` state `GF_DRAW_VS`, the cycle in which
  `vd_done` is seen (line 219) also has `vd_busy = '0'` and
  `vd_draw_valid = '0'`, so line 213 raises `vd_draw_valid` again;
  `gfx_vertex_dispatch` is back in `VD_IDLE` the next cycle and restarts the
  same draw after the DRAW has already been acknowledged.
