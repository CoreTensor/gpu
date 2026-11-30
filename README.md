<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Programmable GPU and display controller

This VHDL-2008 GPU is the graphics and parallel compute device for the
CoreTensor open-source PC. The host submits command packets in memory.
Independent command streamers feed compute, copy and graphics front ends.
Streaming multiprocessors (SMs) run Ordo shaders as SIMD waves, and a display
engine reads a framebuffer for scanout.

```mermaid
flowchart LR
    HOST["Host queues and doorbells"] --> CMD["Command streamers"]
    CMD --> SM["Compute and vertex waves"]
    CMD --> COPY["Copy and fill"]
    VRAM["Framebuffer"] --> DISPLAY["Display scanout"]
```

| Capability | Current RTL |
| --- | --- |
| Host interface | PCI Type 0 configuration, BAR0 registers and doorbells, shared 128-bit AXI4 host DMA, and an MSI-X message interface. System integration supplies PCIe transport. |
| Shader execution | One or two SMs, with 16 lanes per wave and 16 wave slots per SM by default. Integer and floating-point operations, predicates, memory and shared memory are in the integrated cluster. |
| Display and graphics | The integrated graphics front end submits vertex waves. Rasterization, texture sampling and render output stages exist as standalone RTL. The scanout path reads an existing framebuffer in a separate pixel clock domain. |
| Addressing | Engine and SM requests use physical addresses. The TLB and walker RTL are present, with translation requests unwired at the top level. |

The driver and RTL use the same Ordo encodings. Known issues affect
queue release, cross-engine synchronization, shader barriers, MSI-X
programming and scanout. See [BUGS.md](BUGS.md).

## Build and verify

```sh
git clone https://github.com/CoreTensor/gpu.git
cd gpu
make setup
make check
make unit-test MODULE=gpu_e2e_alu_ops
```

`make check` includes the GHDL suite and verifies the checked-in
Ordo-generated VHDL against the pinned spec when Cargo and Ordo are
available. The ECP5 harness exercises command-to-SM compute and copy
with one four-lane SM and with graphics disabled.

See [DESIGN.md](DESIGN.md) for the datapaths and host contracts, [ROADMAP.md](ROADMAP.md) for bring-up, and [CONTRIBUTING.md](CONTRIBUTING.md) for workflow.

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
