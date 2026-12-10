# SystolicArray

An NPU-like 8x8 systolic-array subsystem integrated with the OpenHW Group
CV32E40X RISC-V core.

## Contents

- `rtl/`: systolic array, processing element, scratchpads, DMA, arbitration,
  scheduler, XIF command frontend, and the CV32E40X interface/package changes
  required by the integration.
- `tb/verilator/`: Verilator wrapper, C++ simulation driver, file list, and
  build recipes.
- `test_program/`: bare-metal RV32 programs, including the end-to-end NPU test.
- `docs/`: Chinese build, simulation, and waveform-debugging guides, software notes and PPA summary.

## CV32E40X dependency

This repository contains the NPU-related RTL and verification additions, not a
complete copy of the upstream CPU. It is based on CV32E40X commit `d952cd63`:

<https://github.com/openhwgroup/cv32e40x/tree/d952cd63>

Clone the two repositories into sibling directories and apply the integration files.
The overlay includes the CPU ID and WB stages, OBI interface and CPU package
used by the NPU extension.

```sh
git clone https://github.com/R-DSP-Core/SystolicArray.git
git clone https://github.com/openhwgroup/cv32e40x.git
cd cv32e40x
git checkout d952cd63bc1b4eb58cd893c28ef8283c781e345e
cp -a ../SystolicArray/{rtl,tb,test_program,tools,synthesis,docs} .
```

The copy command uses Bash brace expansion.

## Simulation

With Verilator, Make, Python 3 and a bare-metal RV32 toolchain (or Clang/LLVM
with RISC-V support), run the current end-to-end benchmark from the integrated tree:

```sh
make -C tb/verilator run-program PROGRAM=lenet5
```

See [the LeNet-5 software notes](docs/lenet5_software_implementation.md)
for tensor shapes, DMA layout and WS/OS scheduling. The current design uses
`rtl/systolic_scheduler.sv` and XIF DMA commands. Earlier MMIO examples and
controller documentation describe the historical design.

## Synthesis and PPA

The [integrated PPA report](docs/ppa_20261127.md) records the 500 MHz
pre-layout run and single-image LeNet workload. Reproduction requires local
Synopsys tools, the matching TSMC libraries and SRAM compiler. Generate the
three SRAM configurations with `synthesis/sram/prepare_macros.py` before
running `synthesis/dc/run.sh` in SRAM mode. The alternative Nangate flow
expects a locally supplied `synthesis/lib/NangateOpenCellLibrary_typical.lib`.
Build outputs, traces, compiled technology libraries and external datasets are
local inputs or generated artifacts.

## License

The CV32E40X-derived files retain the upstream Solderpad Hardware License. See
`LICENSE` for its terms. Individual files may additionally carry SPDX license
identifiers.
