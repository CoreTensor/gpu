<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# GPU architecture and integration

The GPU separates command intake from shader execution and memory
movement. A queue manager grants ready host rings to three command
streamers. Each streamer decodes packets and hands work to the relevant
engine. Workgroups run on the SM cluster, while bulk copies and scanout
use dedicated data paths. A shared DMA master carries host-memory
traffic. [Ordo](https://github.com/CoreTensor/ordo) defines the command,
shader and host-visible structures.

```mermaid
flowchart TB
    HOST["PCI config and BAR0"] --> QM["Doorbells and queue manager"]
    QM --> CS["Graphics, async compute and copy streamers"]
    CS --> COMP["Compute and vertex dispatch"]
    CS --> COPY["Copy and fence engines"]
    COMP --> SM["One or two SMs"]
    CS & SM & COPY <--> DMA["Shared host DMA"]
    DMA <--> MEM["System memory"]
    DMA --> SCAN["Scanout DMA and line buffers"]
    SCAN --> PIX["Pixel timing and output"]
    CS & SM & COPY --> FAULT["Fault ring and interrupt status"]
    FAULT --> IRQ["Interrupt message port"]
```

## Integration boundary

| Interface | Contract |
| --- | --- |
| Host configuration | PCI Type 0 config ports, BAR0 base/enable outputs and AXI4-Lite register slave. The integration routes host transactions. |
| Data | 128-bit AXI4 with 64-bit addresses. One round-robin arbiter carries queue, copy, compute, graphics and status traffic. |
| Interrupts | Separate AXI4-Lite master for MSI-X and a pulse IRQ output. MSI-X table programming is currently unwired. |
| Display | Pixel clock and reset, pixel data and timing outputs. The line buffer crosses from the core to the pixel domain. |
| Test sideband | Optional direct queue loading, doorbells, completion/fault strobes and progress probes for RTL/FPGA harnesses. |

## From a host doorbell to completion

1. The host configures an enabled queue, publishes a packet in its power-of-two
   ring and updates the write pointer through the doorbell. The queue
   manager grants a nonempty queue to the corresponding engine class.
2. The streamer latches the producer boundary, reads the command header
   and payload, and follows indirect buffers where present. Ownership
   returns to the queue manager when the consumer reaches the latched
   boundary and the indirect stack is empty.
3. A dispatch validates a kernel object and emits workgroups. The SM
   allocates wave slots, fetches instructions, executes SIMD operations
   and handles load/store or shared-memory requests. A dispatch packet
   can retire at the streamer once its workgroups are issued. Work may
   still be executing on the SM.
4. Copy and fence engines wait for their respective data or response
   handshakes. Faults and progress feed the status path. Software
   must account for the known shared-engine acknowledgement, queue
   release and fence interactions in the current RTL.

## What is connected today

The full queue, command, copy and compute paths are instantiated.
The integrated graphics front end issues vertex work, and scanout can
independently fetch an existing framebuffer. The tile pipeline from
primitive assembly through rasterization, texture and render output
remains standalone. The integrated SM has its own wave sequencing and
LSU; standalone reconvergence and coalescing blocks are outside that
path. The TLB lookup and walker request are idle, so engine addresses
are physical. Trace logic is instantiated with tracing disabled.
See [BUGS.md](BUGS.md) and [ROADMAP.md](ROADMAP.md).

## Host DMA channels

DMA channel map (`dma_arbiter`, `G_ROUND_ROBIN => true`):

| Read ch | Client | Write ch | Client |
|---|---|---|---|
| 0, 1, 2 | `cmd_streamer` GFXC, ASYNC_C, COPY | 0 | `fence_unit` |
| 3 | `copy_engine` (with read-data backpressure) | 1 | `copy_engine` |
| 4 | `vm_walker` | 2 | `fault_ring_writer` |
| 5, 6 | `sm_cluster` 0, 1 | 3, 4 | `sm_cluster` 0, 1 |
| 7 | `compute_frontend` | 5 | `debug_trace` |
| 8 | `fence_unit` | 6 | `gfx_frontend` |
| 9, 10 | `gfx_frontend`, `gfx_scanout` | | |

DMA requests carry a 64-bit address and a beat count (1-256); each beat is
16 bytes. Unused channels (no SM1, no graphics) are tied to the idle
request constants.

## Host interface

**PCIe configuration** (`pci_cfg_msix` from `common`): vendor 0x1234,
device 0x0200, class 0x030200, 64-bit 64 KB BAR0, MSI-X capability at 0x50
with 6 vectors (table at BAR0 0x2000, PBA at 0x3000), power-management
capability at 0x60.

**BAR0 registers** (`bar0_mmio`, AXI4-Lite, 32-bit):

| Offset | Register | Access |
|---|---|---|
| 0x0000 | DEVICE_ID (`GPU_DEVICE_ID_VAL`) | RO |
| 0x0004 | DEVICE_CAPS (bits 11:8 = SM count, bits 6:4 = engine mask) | RO |
| 0x0010 / 0x0014 | CTX_TABLE_BASE lo/hi | RW |
| 0x0018 | CTX_TABLE_SIZE | RW |
| 0x0020 | INTR_STATUS: sticky OR of engine interrupt pulses, write-1-to-clear | RW1C |
| 0x0024 | INTR_ENABLE | RW |
| 0x0030 | TLB_GLOBAL_INV: any write pulses a global TLB invalidate | WO |
| 0x0040-0x004C | GFX_STATUS, GFX_PERF_TRIS/FRAGS/PIX (inputs tied to 0) | RO |
| 0x1000-0x107C | Doorbells, one 32-bit slot per queue (snooped by `gpu_top`; `bar0_mmio` ignores them and reads return 0) | WO |
| 0x2000 | SCANOUT_CTRL (bit 0 = enable) | RW |
| 0x2004 / 0x2008 | FB_BASE lo/hi | RW |
| 0x200C | FB_STRIDE (scanout uses bits 15:0) | RW |
| 0x2010 / 0x2018 | H_ACTIVE / V_ACTIVE: active [15:0], back porch [31:16] | RW |
| 0x2014 / 0x201C | H_TIMING / V_TIMING: front porch [15:0], sync width [31:16] | RW |

CTX_TABLE_BASE is currently used only as the fault ring base (section 7).
Contexts and queue descriptors are not fetched from memory; queue
descriptors enter through the `qm_load_*` sideband.

**Doorbells** (`gpu_doorbells`): 32 sequence registers; a write stores the
value and pulses `db_update(q)`. `gpu_top` feeds it from three sources in
priority order: a WRITE_MMIO command whose DWORD address is 0x400-0x41F, a
snoop of BAR0 AXI writes to 0x1000-0x107F (address and data must be valid in
the same cycle; once per transaction), and the external sideband.

**Interrupts**: six sources map to MSI-X vectors (`gpu_hw_pkg`):
CMD_DONE (0, `compute_frontend` completes a DISPATCH: all workgroups handed
to SMs, or a validation/DMA fault), FAULT (1, fault entry written), FENCE (2, SIGNAL_FENCE complete), COPY_DONE (3), VSYNC (4),
RENDERPASS_DONE (5). The same pulses feed `msix_engine`, the INTR_STATUS
register, and `irq`, which is the AND of the instantaneous pulse vector with
INTR_ENABLE.

## Command processor

**Queue manager** (`queue_manager`): 32 queue slots holding ring base, ring
size, flags, rptr and wptr. A doorbell update on a loaded slot sets its wptr
to the doorbell value. Each engine class (GFXC, ASYNC_C, COPY, selected by
`Q_FLAG_CLASS_*`) has its own round-robin pointer; a slot is eligible when
loaded, enabled, not busy, `rptr /= wptr`, and of that class. The streamer
accepts a grant (slot becomes busy) and later releases it with the new
rptr.

**Command streamer** (`cmd_streamer`, one per engine, generic `ENGINE_ID`):
rptr and wptr are monotonic byte offsets; the DMA address is
`ring_base + (rptr & (ring_size - 1))`, so ring sizes must be powers of two
(asserted in simulation). The wptr is latched at grant time; the streamer
releases the queue when `rptr = wptr` and the IB stack is empty.

- It reads one 16-byte beat at rptr: DWORD 0 is the header, DWORDs 1-3 are
  the start of the payload. Further beats are fetched when `len_dw > 4`.
  At most 8 payload DWORDs are kept (`cmd_data`, 256 bits; payload DWORD
  *n* is `cmd_data(32n-1 downto 32(n-1))`).
- Header (`cmd_decoder`): `[7:0]` opcode, `[15:8]` engine, `[23:16]` len_dw
  (total, including the header), `[31:24]` flags. `cmd_decoder` also computes
  opcode validity and engine match; `cmd_streamer` does not use them.
- NOP advances rptr by `len_dw*4` locally. INDIRECT_BUFFER pushes
  {base, size, return rptr, wptr} onto a 4-deep stack and switches to the IB
  (payload DW1-2 base, DW3 size in bytes; rptr 0, wptr = size). An empty IB
  pops the stack. A DMA read error releases the queue.
- Other commands are presented on a valid/ready interface; rptr advances
  by `len_dw*4` after the handshake.

**Routing** (combinational process in `gpu_top`):

| Streamer | DISPATCH | BEGIN_RP/DRAW/END_RP | COPY/COPY_2D/FILL | SIGNAL/WAIT_FENCE | TLB_INV, WRITE_MMIO | Other |
|---|---|---|---|---|---|---|
| GFXC | `compute_frontend` | `gfx_frontend` | dropped | `fence_unit` | handled in `gpu_top` | dropped |
| ASYNC_C | `compute_frontend` (stalls while GFXC uses it) | dropped | dropped | `fence_unit` | handled | dropped |
| COPY | dropped | dropped | `copy_engine` | `fence_unit` | handled | dropped |

The fence unit, TLB_INV and WRITE_MMIO paths are shared; GFXC has priority,
then ASYNC_C, then COPY. TLB_INV and WRITE_MMIO complete in one cycle.

**Payload layouts** (DWORD numbers after the header):

| Command | Payload |
|---|---|
| DISPATCH (len 9) | DW1-2 kernel object address, DW3-4 param address, DW5 desc_root, DW6 {grid_y, grid_x}, DW7 {group_x, grid_z}, DW8 {group_z, group_y} (16-bit fields, low half first) |
| SIGNAL_FENCE | DW1-2 address, DW3-4 64-bit value |
| WAIT_FENCE | DW1-2 address, DW3-4 value, DW5 poll limit (0 = wait forever) |
| COPY | DW1-2 source, DW3-4 destination, DW5 byte count |
| COPY_2D | DW1-2 source, DW3-4 destination, DW5 {rows[31:16], row_bytes[15:0]}, DW6 {dst_pitch[31:16], src_pitch[15:0]} |
| FILL | DW1-2 destination, DW3 byte count, DW4 32-bit pattern |
| TLB_INV | DW1 VMID, DW2-3 VA; VA /= 0 invalidates by VA, else VMID /= 0 by VMID, else global |
| WRITE_MMIO | DW1 DWORD address, DW2 value (only the doorbell range has an effect) |
| BEGIN_RENDERPASS | DW1-2 fb_base, DW3 fb_stride, DW4-5 zb_base, DW6 zb_stride, DW7 {height, width}, DW8 {clear_color[31:16], depth_store, color_store, depth_load_op, color_load_op, depth_write, blend_mode, depth_func, depth_fmt, color_fmt} |
| DRAW | DW1 vertex_count, DW2 first_vertex, DW3-4 VS address, DW5-6 FS address, DW7[5:0] num_varyings, DW8 desc_root |

A command completes (ready returns to the streamer) when: the fence write
response arrives or the wait condition is met; all copy bursts are written;
all workgroups of a DISPATCH have been handed to SMs (not when they finish);
all vertex waves of a DRAW have been handed to SMs; END_RENDERPASS has
pulsed RENDERPASS_DONE.

## Engines

**Fence unit** (`fence_unit`): SIGNAL_FENCE writes the 64-bit value as one
16-byte beat with byte strobes selecting the 8-byte half given by address
bit 3, then pulses the FENCE interrupt. WAIT_FENCE reads the same location,
compares unsigned `>=`, and retries after 8 idle cycles until the poll limit
(fault `FAULT_WATCHDOG_TIMEOUT`). DMA errors raise `FAULT_DMA_READ_ERROR` /
`FAULT_DMA_WRITE_ERROR`. One fence command is in flight at a time across all
streamers.

**Copy engine** (`copy_engine`): COPY, COPY_2D and FILL. Each burst is
limited to 256 beats and split at 4 KB boundaries of the destination (and of
the source for copies). COPY streams read beats straight into write beats,
using read-data backpressure so only one beat is buffered; source and
destination are not realigned relative to each other. The last beat of a
transfer uses a partial strobe. COPY_2D runs the same loop per row and steps
row bases by the pitches. DMA errors produce a fault entry tagged
`ENGINE_COPY`.

**Compute front end** (`compute_frontend`, generics `G_LANES`, `G_MAX_REGS`,
`G_SHARED_MEM`): fetches the 32-byte kernel object header in two beats and
checks magic (`KOBJ_MAGIC`), ISA version, `max_regs <= G_MAX_REGS`,
`shared_bytes <= G_SHARED_MEM` and `code_size <= GPU_MAX_CODE_SIZE`; failures
raise `FAULT_KERNEL_VALIDATION`. Waves per workgroup are
`ceil(group_x*group_y*group_z / G_LANES)`, capped at 15. Grid dimensions are
in threads; workgroup counts per axis come from three sequential 16-cycle
restoring divisions (`ceil(grid / group)`). Workgroups are emitted X
innermost as `workgroup_desc_t` (shader type CS).

## Virtual memory

**Walker** (`vm_walker`): 4-level walk (L4 to L1) over a 48-bit VA with
9-bit indices and 4 KB pages. Each level issues a single-beat read and takes
the 8-byte PTE from the half selected by address bit 3. PTE bits: 0 present,
1 write, 2 user, 3 uncached, 4 exec, 5 global, 51:12 PPN. Non-present
entries fault with `FAULT_PAGE_NOT_PRESENT`; the leaf checks write and exec
permission (`FAULT_PERM_VIOLATION`). The response carries PA, VMID and VA.

**TLB** (`vm_tlb`, `NUM_ENTRIES` = 32 in `gpu_top`): fully associative,
registered one-cycle lookup tagged by VMID and VPN (VA[47:12]), PPN
PA[51:12], 5 permission bits stored (read, write and exec checked against
the access type), FIFO replacement.
Invalidation by VMID, by VA, or global. In `gpu_top` it is filled from
successful walker responses with all permissions set and invalidated by
BAR0 TLB_GLOBAL_INV or the TLB_INV command; its lookup port is idle.

**Faults** (`fault_ring_writer`): `gpu_top` selects one fault source per
cycle (fence, copy, compute front end, graphics front end, SM0, SM1, walker
in that priority) and presents it as a `fault_entry_t`. The writer accepts a
new entry only when idle, writes it as two beats in a 32-byte slot (beat 0:
reason, engine, VMID, VA; beat 1: info), advances a monotonic wptr modulo
the ring size and pulses the FAULT interrupt. `gpu_top` currently supplies
CTX_TABLE_BASE as the ring base and a fixed 4 KB ring size.

## SM cluster

**Execution model** (`sm_cluster`, generics `G_LANES`, `G_WAVES`, `G_REGS`,
`G_SHARED_MEM`, `G_ENABLE_FLOAT`): one workgroup at a time, one instruction
at a time, as a multi-cycle FSM (IDLE, INIT_WAVES, FETCH_REQ, FETCH_DATA,
DECODE, REG_READ, EXECUTE, then a unit wait state (LSU, SMEM, ATOM_READ_RD /
ATOM, FLOAT) or BRANCH / BRANCH_EVAL, WRITEBACK, RETIRE, DONE, FAULT). There is no instruction cache: every instruction is a
one-beat DMA read at `PC & ~0xF`, and the word is selected by PC[3:2]. All
waves of the workgroup start at `kernel_addr[31:0] + entry_pc` with all lanes
enabled. The current wave runs until RET; RETIRE then switches to the lowest
valid wave, and DONE pulses `done_valid` when none remain. Faults abandon the
workgroup without `done_valid`. A single DMA read channel is multiplexed
between instruction fetch, the LSU and atomics; the write channel between
the LSU and atomics.

**Instruction format** (32-bit): `[7:0]` opcode, `[13:8]` rd, `[19:14]` rA,
`[25:20]` rB, `[31:26]` subop; imm12 = `[31:20]`, imm18 = `[31:14]`.
`sm_decode` is combinational and classifies opcodes into ALU-R3, CMP, PRED,
CTRL, MEM, SHARED (also BAR_WG and fences), ATOMIC, SREG, ALU-IMM, FLOAT,
TEX, QUAD_SHFL, INTERP and ILLEGAL. Illegal opcodes fault with
`FAULT_ILLEGAL_PACKET`. Because imm12 overlaps rB, stores (STW/STB/STH/STSW)
read rd on register port B as the store data.

**Register file** (`sm_regfile`): `NUM_WAVES x NUM_REGS x NUM_LANES` 32-bit
words, per-lane banks, two synchronous read ports and one write port with a
per-lane mask (the current exec mask).

**ALU** (`sm_alu`): integer operations are combinational per lane: ADD, SUB,
AND, OR, XOR, SHL, SHR, SAR, signed/unsigned MIN/MAX, MUL_LO, the immediate
forms with sign-extended imm12, MOV (copies rA), CMP (8 conditions selected
by subop, result to a predicate register) and QUAD_SHFL (swap within
2x2 quads in X or Y, by subop bit 0). Float operations go through one shared
single-lane unit that iterates over lanes: FADD, FSUB, FMUL, I2F, F2I, FMIN,
FMAX, FCMP (result to a predicate register), FRCP and FRSQ (256-entry LUT
seed, two tables by exponent parity for FRSQ, plus two Newton-Raphson
iterations), FSQRT (x times rsqrt(x)). Inputs
and results flush denormals to zero. With `G_ENABLE_FLOAT = false` the float
unit is removed. TEX and INTERP decode as legal but have no execution path;
they take the generic ALU write-back, which writes zero.

**Predicates, branches and SREGs** (`sm_predicate`): 4 predicate registers
per wave; PAND/POR/PXOR/PNOT/PMOV; branch evaluation reports the taken lanes
and whether all or none of the active lanes are taken. BRA and PBRA target
`PC + sext(imm18)*4`; PBRA names its predicate in rd[1:0]. PBRA falls
through when no lane is taken, otherwise branches; on partial divergence the
exec mask is narrowed to the taken lanes. There is no reconvergence: the
not-taken lanes do not resume (the reconvergence stacks in `sm_wave_state`
are not wired in). SREG returns, per lane: LANE_ID, LOCAL_X (= lane),
LOCAL_Y/Z (= 0), GROUP_X/Y/Z (workgroup ID), GLOBAL_X (`wg_id_x*group_x +
lane`), GLOBAL_Y/Z (`wg_id*group`), DESC_ROOT, PARAM_LO/HI; other indices
return 0.

**Load/store** (`sm_lsu`): address = rA + sext(imm12), zero-extended to
64 bits; `sm_cluster` passes base 0 and size all-ones, so the per-lane
bounds check never fires. Lanes are processed serially, one single-beat DMA
read or write per active lane. LDW/LDP return a 32-bit word, LDH/LDB
zero-extend; STW/STH/STB write with byte strobes. DMA errors fault the
workgroup with `FAULT_PERM_VIOLATION`.

**Shared memory** (`sm_sharedmem`, `MEM_SIZE` = `G_SHARED_MEM`): a single
32-bit-wide BRAM; LDSW/STSW take the byte address from rA (word index from
address bits 13:2) and service active lanes one at a time.

**Barrier** (`sm_barrier`, `MAX_WG` = 16): counts BAR_WG arrivals per
workgroup (indexed by `wg_id_x[7:0]`) and pulses a release when the count
reaches the wave count. `sm_cluster` does not use the release and does not
stall waves at BAR_WG. FENCE_WG and FENCE_DEV are no-ops in this in-order
pipeline.

**Atomics** (`sm_atomics`): ATOM_ADD and ATOM_CAS as serial per-lane
read-modify-write over DMA. Address from rA (32-bit, zero-extended); ADD
operand rB; CAS compares with rB and stores rd. The old value is written to
rd.

**Standalone SM blocks** (not instantiated): `sm_scheduler` picks the next
ready wave round-robin (valid, not waiting at a barrier, scoreboard clear);
`sm_wave_state` holds per-wave state, a free-list bitmap and reconvergence
stacks of depth `RECONV_DEPTH` (generic, default 8); `sm_coalescer` groups per-lane addresses
by 16-byte line and issues one DMA transaction per unique line.

## Graphics and scanout

**Integrated front end** (`gfx_frontend`): BEGIN_RENDERPASS latches a
`renderpass_desc_t` and enters the render pass; DRAW or END_RENDERPASS
outside a render pass faults with `FAULT_ILLEGAL_PACKET`. DRAW latches a
`draw_desc_t` and runs `gfx_vertex_dispatch`, which emits
`ceil(vertex_count / GPU_LANES)` one-wave workgroups (shader type VS,
`group_x = GPU_LANES`). END_RENDERPASS goes through a placeholder flush and
pulses RENDERPASS_DONE. Vertex workgroups share the SM dispatch path with
compute; compute has priority.

**Standalone pipeline stages** (tile-based, 16x16 tiles):

| Stage | Entity | Function |
|---|---|---|
| Primitive assembly | `gfx_prim_assembly` | TRI_LIST triangles from a local buffer of 128-bit {w, z, y, x} vertices |
| Triangle setup | `gfx_tri_setup` | Edge equations, bounding box, 64-bit signed 2x area; culls area <= 0 (back-facing or degenerate) |
| Binning | `gfx_tile_binner` | Appends `tri_id` to the bin list of every overlapped tile; up to 64 entries per tile, 64 tiles (8x8 grid, 128x128 pixels) |
| Tile control | `gfx_tile_ctrl` | Per-tile clear / process / flush lifecycle and double-buffer swap |
| Rasterizer | `gfx_rasterizer` | Edge functions over 2x2 quads within the bbox clamped to the tile, top-left fill rule, up to 1 quad per cycle |
| Hi-Z | `gfx_hiz` | Per-tile 4x4 grid of 4x4-pixel blocks with min/max depth; rejects quads that cannot pass |
| Fragment dispatch | `gfx_frag_dispatch` | Packs 4 quads into one 16-lane FS wave with fragment SREG values |
| Attribute buffer | `gfx_attr_buffer` | 3 vertices x 32 varyings plus 2-bit interpolation modes, for INTERP |
| Texture | `gfx_tex_unit`, `gfx_tex_cache` | Nearest-neighbour sampling of RGBA8 to float32; 4 KB direct-mapped cache (256 x 16-byte lines) with external fill |
| ROP | `gfx_rop` | 4 parallel depth-compare and alpha-blend units, one quad per cycle |
| Tile buffer | `gfx_tile_buffer` | 16x16 RGBA8 color and float32 depth, 4 banks by quad position, double-buffered |

**Scanout** (`gfx_scanout`): `gfx_scanout_timing` generates hsync, vsync and
active from the BAR0 timing registers in the `pixel_clk` domain (the
registers are assumed stable while scanning, without synchronizers).
In the core domain, a DMA reader waits for a frame start, then fetches each
line from `fb_base + line * fb_stride[15:0]` as 32-bit RGBA8 pixels, 4 per
beat, in bursts split at 4 KB and 256 beats, into `gfx_scanout_linebuf`
(three line buffers of up to 2048 pixels, written in `core_clk`, read in
`pixel_clk`). Frame start and vsync cross to the core domain as toggles
through two-flop synchronizers; vsync raises the VSYNC interrupt.

## Debug trace

`debug_trace` contains a trace-ring writer (event entries to memory over DMA
write channel 5) and counters for cycles, dispatches, wave completions,
stalls and fences, plus debug knob inputs. In `gpu_top` it is instantiated
with tracing disabled and its counter outputs unconnected; `gpu_top`'s own
`dbg_progress` output is a sticky high-water mark of command-pipeline
progress: 1 doorbell write, 2 GFXC grant, 4 GFXC command valid, 5 DISPATCH
handshake with `compute_frontend`, 6 workgroup valid, 7 SM0 done.

## Clocking and reset

The core runs on a single clock `clk` with a synchronous, active-high `rst`.
The only other domain is
`pixel_clk` / `pixel_rst`, used by the scanout timing generator and the read
side of the line buffer. There are no other clock-domain crossings.

## Parameters

| Generic | Entity | Default | Meaning |
|---|---|---|---|
| `G_NUM_SM` | `gpu_top` | 2 | 1 or 2 SM clusters; with 1, SM1 and its DMA channels are tied off and all workgroups go to SM0 |
| `G_LANES` | `gpu_top`, `compute_frontend`, `sm_cluster` | `GPU_LANES` (16) | SIMD lanes per wave (power of two) |
| `G_WAVES` | `gpu_top`, `sm_cluster` | `GPU_WAVE_SLOTS` (16) | Wave slots per SM |
| `G_REGS` | `gpu_top` (`G_MAX_REGS` in `compute_frontend`), `sm_cluster` | `GPU_MAX_REGS` (64) | Registers per lane |
| `G_SHARED_MEM` | `gpu_top`, `compute_frontend`, `sm_cluster` | `GPU_SHARED_MEM_SIZE` (16384) | Shared memory bytes per SM |
| `G_ENABLE_GFX` | `gpu_top` | true | Instantiate `gfx_frontend` and `gfx_scanout`; when false, graphics commands are consumed and discarded and outputs tie low |
| `G_ENABLE_FLOAT` | `sm_cluster` | true | Float unit (not exposed by `gpu_top`) |
| `ENGINE_ID` | `cmd_streamer` | `ENGINE_GFXC` | Engine served by this streamer |
| `NUM_ENTRIES` | `vm_tlb` | 32 | TLB entries |

`GPU_DEVICE_CAPS_VAL` reports 2 SMs regardless of `G_NUM_SM`.

## ECP5 FPGA harness

`fpga/ecp5/gpu_megatest.vhd` is a pure-RTL test harness (no CPU) for the
ECP5-5G evaluation board, which has no display output, only 8 LEDs. It
instantiates `gpu_top` with `G_NUM_SM = 1`, `G_LANES = 4`, `G_WAVES = 4`,
`G_REGS = 16`, `G_SHARED_MEM = 4096`, `G_ENABLE_GFX = false`, connects the
DMA master to a 16 KB `eth_bram_axi_slave` (from `common`), and runs from a
12 MHz PLL output (`gpu_pll_top.v`, 12 to 12 MHz, used for clock cleanup and
lock). Reset is held until PLL lock plus a settle delay.

The harness loads two queue descriptors through the sideband (queue 0:
GFXC ring at 0x400; queue 1: COPY ring at 0x800; both 1 KB), writes each
phase's kernel, input data and command into BRAM through the BRAM's direct
port, rings the doorbell through the external sideband, waits for SM0 done,
copy done or a fault, and checks the output words.

BRAM layout (16 KB, 0x0000-0x3FFF):

| Range | Use |
|---|---|
| 0x0000-0x001F | Kernel object header (32 B; entry_pc = 0x20) |
| 0x0020-0x00FF | Kernel code (up to 224 B) |
| 0x0100-0x01FF | Output data buffer |
| 0x0200-0x02FF | Input data buffer |
| 0x0400-0x07FF | Command ring 0, GFXC (1 KB) |
| 0x0800-0x0BFF | Command ring 1, COPY (1 KB) |
| 0x1000-0x1FFF | Copy engine target region |

Phases: 1 ALU smoke (SREG, ADDI, SHLI, ADD, STW, RET); 2 load/store (LDW,
STW); 3 predicate and branch (CMP.LT, PBRA, BRA); 4 shared memory and
barrier (STSW, LDSW, BAR_WG); 5 copy engine FILL (16 bytes of 0xDEADBEEF at
0x1000). Phases 1-4 are DISPATCH commands on the GFXC queue; phase 5 is a
FILL on the COPY queue.

LED protocol (active-low outputs):

- LED7: heartbeat (bit 24 of a free-running counter, about 2.8 s period at
  12 MHz).
- While running: LED6:0 show the current test number.
- Pass: knight-rider sweep on LED6:0.
- Fail: LED6:4 show a failure code and LED3:0 a detail value. Code `010`:
  fault reported by `gpu_top` (detail = phase). Code `100`: output mismatch
  (detail = phase). Code `0x1`: 60 s per-phase watchdog expired (code bit 1 =
  `sm0_dbg_state(4)`, detail = `sm0_dbg_state(3:0)`, the SM pipeline state or
  LSU sub-state).

Helpers: `gpu_crc_pixel_sink.vhd` computes a CRC32 (polynomial 0x04C11DB7)
over active `vid_pixel` values per frame and latches it on the vsync falling
edge, as a display substitute; `gpu_dma_arb_lite.vhd` is a minimal
2-read/1-write single-beat DMA arbiter. Neither is instantiated by
`gpu_megatest` or by any testbench other than its own unit test
(`tb_gpu_crc_pixel_sink`, `tb_gpu_dma_arb_lite`). Synthesis targets live in
`fpga/ecp5/ecp5.mk`.

## ISA and source reference

| Package | Origin | Contents |
|---|---|---|
| `gpu_isa_pkg` | generated | Hardware configuration constants (`GPU_LANES`=16, `GPU_WAVE_SLOTS`=16, `GPU_MAX_REGS`=64, `GPU_PRED_REGS`=4, `GPU_RECONV_DEPTH`=8, `GPU_SHARED_MEM_SIZE`=16384, `GPU_SM_COUNT`=2, `GPU_IB_STACK_DEPTH`=4, `GPU_PAGE_SIZE`=4096, `GPU_MAX_CODE_SIZE`=65536), engine IDs, command opcodes, context/queue flags, fault codes, descriptor types, kernel-object magic/version, instruction opcodes, CMP codes, SREG indices, graphics enums |
| `gpu_types_gen_pkg` | generated | `cmd_header_t`, `gpu_context_t`, `queue_desc_t`, `fault_entry_t`, `kernel_obj_header_t`, descriptor records, ordo's `pb_header_t` |
| `gpu_hw_pkg` | generated | Context/queue limits (4 contexts x 8 queues = 32), MMIO offsets, `GPU_DEVICE_ID_VAL`, MSI-X vector assignment |
| `gpu_pkg` | hand-written | `GPU_DEVICE_CAPS_VAL` (compound bitfield not yet generated) |
| `gpu_types_pkg` | hand-written | Implementation records: PTE, TLB and walker request/response, `dispatch_info_t`, `workgroup_desc_t`, `wave_state_t` |
| `gpu_gfx_pkg` | hand-written | Tile size (16x16), renderpass/draw descriptors, `tri_setup_t`, `frag_quad_t`, `pb_param_hdr_t`, float32 <-> s16.16 conversion |
| `pci_gpu_pkg` | hand-written | PCI IDs, class code, BAR0 constants (used by testbenches; `gpu_top` passes literals to `pci_cfg_msix`) |

The three generated packages are produced by `ordo-isatool` from
`ordo/isa.toml` and `ordo/hw.toml` (`isa.mk`). They are committed and never
hand-edited: change ordo, bump the pin, run `make gen-isa`. `make
check-isa` regenerates into `work/isa-gen/` and fails on drift. RTL-internal
records use names that do not collide with spec names (`pb_param_hdr_t`
versus the spec's `pb_header_t`).

See [gpu_top](rtl/gpu_top.vhd) for wiring and [sources.mk](sources.mk)
for compile order. The enabled GHDL suite and the generated-interface
check run with `make check`. The ECP5 harness exercises
a reduced compute configuration with a BRAM memory model.
