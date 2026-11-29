# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# GPU RTL sources
ifndef GPU_SOURCES_MK
GPU_SOURCES_MK := 1
# Self-locating: paths below are relative to this file's directory,
# so an integration repo can include it from a submodule.
GPU_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))

GPU_PKGS := $(GPU_DIR)/rtl/pci_gpu_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_isa_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_hw_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_types_gen_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_types_pkg.vhd \
            $(GPU_DIR)/rtl/gpu_gfx_pkg.vhd

GPU_RTL := $(GPU_DIR)/rtl/bar0_mmio.vhd \
           $(GPU_DIR)/rtl/cmd_decoder.vhd \
           $(GPU_DIR)/rtl/gpu_doorbells.vhd \
           $(GPU_DIR)/rtl/queue_manager.vhd \
           $(GPU_DIR)/rtl/cmd_streamer.vhd \
           $(GPU_DIR)/rtl/fence_unit.vhd \
           $(GPU_DIR)/rtl/copy_engine.vhd \
           $(GPU_DIR)/rtl/vm_tlb.vhd \
           $(GPU_DIR)/rtl/vm_walker.vhd \
           $(GPU_DIR)/rtl/fault_ring_writer.vhd \
           $(GPU_DIR)/rtl/compute_frontend.vhd \
           $(GPU_DIR)/rtl/sm_wave_state.vhd \
           $(GPU_DIR)/rtl/sm_scheduler.vhd \
           $(GPU_DIR)/rtl/sm_regfile.vhd \
           $(GPU_DIR)/rtl/sm_decode.vhd \
           $(GPU_DIR)/rtl/sm_alu.vhd \
           $(GPU_DIR)/rtl/sm_lsu.vhd \
           $(GPU_DIR)/rtl/sm_predicate.vhd \
           $(GPU_DIR)/rtl/sm_coalescer.vhd \
           $(GPU_DIR)/rtl/sm_sharedmem.vhd \
           $(GPU_DIR)/rtl/sm_barrier.vhd \
           $(GPU_DIR)/rtl/sm_atomics.vhd \
           $(GPU_DIR)/rtl/sm_cluster.vhd \
           $(GPU_DIR)/rtl/debug_trace.vhd \
           $(GPU_DIR)/rtl/gfx_tile_buffer.vhd \
           $(GPU_DIR)/rtl/gfx_rop.vhd \
           $(GPU_DIR)/rtl/gfx_tri_setup.vhd \
           $(GPU_DIR)/rtl/gfx_rasterizer.vhd \
           $(GPU_DIR)/rtl/gfx_hiz.vhd \
           $(GPU_DIR)/rtl/gfx_tile_binner.vhd \
           $(GPU_DIR)/rtl/gfx_attr_buffer.vhd \
           $(GPU_DIR)/rtl/gfx_tex_cache.vhd \
           $(GPU_DIR)/rtl/gfx_tex_unit.vhd \
           $(GPU_DIR)/rtl/gfx_frag_dispatch.vhd \
           $(GPU_DIR)/rtl/gfx_tile_ctrl.vhd \
           $(GPU_DIR)/rtl/gfx_vertex_dispatch.vhd \
           $(GPU_DIR)/rtl/gfx_prim_assembly.vhd \
           $(GPU_DIR)/rtl/gfx_frontend.vhd \
           $(GPU_DIR)/rtl/gfx_scanout_timing.vhd \
           $(GPU_DIR)/rtl/gfx_scanout_linebuf.vhd \
           $(GPU_DIR)/rtl/gfx_scanout.vhd \
           $(GPU_DIR)/rtl/gpu_top.vhd

# FPGA/test helpers: the BRAM AXI slave used by the ECP5 megatest and
# tb_gpu_top_pipe, plus a pixel CRC sink and lite DMA arbiter that only their
# own unit tests instantiate.  Kept separate from GPU_RTL so integrations
# (soc) only pull in the GPU itself.
GPU_FPGA_HELPERS := $(GPU_DIR)/fpga/ecp5/gpu_crc_pixel_sink.vhd \
                    $(GPU_DIR)/fpga/ecp5/gpu_dma_arb_lite.vhd \
                    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
endif
