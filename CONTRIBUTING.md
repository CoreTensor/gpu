<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Contributing to gpu

## Where issues and pull requests go

| Topic | Repository |
|---|---|
| RTL behavior, testbenches, gpu-specific tools and FPGA harnesses | **gpu** (here) |
| Generic make rules, GHDL/yosys/nextpnr invocation, board files, Docker image | **rtl-build** |
| Shared packages and components (AXI, DMA, MSI-X, PCI config space) | **common** |

## Workflow

1. Fork and create a branch.
2. `make setup` (pinned submodules), make the change, and run `make check`.
   It must pass before a pull request is reviewed.
3. If the change needs a change in a dependency (for example rtl-build or
   common), edit both working trees and test locally with the submodule
   checkout or an override (`make check RTL_BUILD=../rtl-build`). Open the
   dependency's pull request first; after it merges, pin the merged commit
   here (child first, parent second). Do not point `.gitmodules` at a fork.
   Details: `rtl-build/docs/workflow.md`.
4. Keep commits focused, with descriptive messages.

New files carry the SPDX header used throughout the repository
(copyright CoreTensor Inc., license CERN-OHL-S-2.0).

## Contribution terms

This repository is licensed under CERN-OHL-S-2.0, and CoreTensor Inc.
also offers it under alternative commercial terms. To keep that possible,
substantive contributions require a contributor agreement with
CoreTensor Inc. before they can be merged. Please open an issue to
discuss a change before investing significant work in it. Small fixes
(typos, documentation) are welcome as pull requests.
