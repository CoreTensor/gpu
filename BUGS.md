<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix.

## Scanout read-ready has two drivers

- **Cause:** in `rtl/gpu_top.vhd`, `arb_rd_data_rdy` is assigned by an
  aggregate (`RD_CH_COPY_ENG => copy_rd_data_rdy, others => '1'`) and
  element `RD_CH_SCANOUT` is also driven by `gfx_scanout`'s
  `dma_rd_data_rdy` port, so it resolves to 'X' whenever scanout drives '0'
  (with `G_ENABLE_GFX=true`).

## Vertex shaders start at twice the shader address

- **Cause:** `gfx_vertex_dispatch` sets both `kernel_addr <= vs_addr` and
  `entry_pc <= vs_addr(31 downto 0)`; `sm_cluster` starts waves at
  `kernel_addr + entry_pc`.

## MSI-X table overlaps the scanout registers

- **Cause:** `gpu_top` configures `pci_cfg_msix` with the MSI-X table at
  BAR0 0x2000 and the PBA at 0x3000, but `bar0_mmio` decodes the scanout
  registers at 0x2000-0x201C. MSI-X table writes are also not wired
  (`tbl_wr_en` tied '0'), and `pci_gpu_pkg.GPU_MSIX_TABLE_SIZE` (4) does not
  match the 6 vectors used.

## Suspected (found by code reading, not yet confirmed)

- **queue_manager:** after a grant is accepted, the round-robin search can
  overwrite `*_granted_qid` with another eligible queue of the same class;
  the release then completes the wrong queue and the original stays busy.
  Needs more than one active queue per class.
- **cmd_streamer:** with the IB stack full, `CS_IB_PUSH` returns to
  `FETCH_HDR` without advancing rptr (infinite repeat); `len_dw=0` loops
  forever; `engine_match`/`valid_opcode` are ignored, so
  `FAULT_ILLEGAL_PACKET` is never raised; reads at unaligned rptr take the
  header from `data(31:0)`, which only works with a slave that returns bytes
  from the requested address (as `eth_bram_axi_slave` does), not a standard
  AXI slave.
- **Interrupts:** `irq` is built from the instantaneous pulse vector, not
  the sticky INTR_STATUS register; CMD_DONE fires when a DISPATCH is
  accepted, not when the work completes.
- **sm_cluster:** BAR_WG never stalls waves (`bar_release_valid` unused;
  waves run one at a time to RET), so barriers do not synchronize
  multi-wave workgroups; `wave_valid_mask` is not cleared after a fault;
  `compute_frontend` caps waves at 15 without checking `G_WAVES`, so on the
  FPGA build (`G_WAVES=4`) a group of more than 16 threads indexes past the
  wave arrays. With `G_ENABLE_FLOAT=false`, float ops hang in
  `ST_FLOAT_WAIT` with no fault.
- **Unimplemented but legal:** TEX and INTERP decode as legal but write 0;
  SREGs 13-22 (VERTEX_ID, FRAG_*) return 0.
- **sm_sharedmem:** always indexes with address bits 13:2 regardless of
  `MEM_SIZE`, so with 4 KB (FPGA build) addresses of 4 KB and up are out of
  range.
- **fault_ring_writer:** drops faults that arrive while busy (and the
  priority mux in `gpu_top` drops simultaneous ones); uses a runtime
  `mod fault_ring_size` (combinational divider); tags every non-copy fault
  `ENGINE_GFXC`.
- **fence_unit:** shared, and WAIT_FENCE holds it while polling, so a WAIT
  on GFXC for a SIGNAL from COPY would deadlock.
- **gfx_scanout:** the DMA reader advances lines without waiting for a free
  buffer (can overrun the triple buffer); `h_active=2048` wraps the 9-bit
  beat count to 0; only `fb_stride[15:0]` is used. `MMIO_SCANOUT_STATUS`
  (0x2020) is not decoded.
- **Constants:** `GPU_DEVICE_CAPS_VAL` always reports 2 SMs.
