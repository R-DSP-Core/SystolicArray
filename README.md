# SystolicArray

An NPU-like 8x8 systolic-array subsystem integrated with the OpenHW Group
CV32E40X RISC-V core.

## Clone and run

The repository includes the CV32E40X CPU RTL (based on upstream revision
`d952cd63`), NPU RTL, simulation clock gate, Verilator testbench and bare-metal
software. On Linux, install Verilator 5, GNU Make, a compatible C++ compiler,
Python 3 and either a bare-metal RISC-V GCC/binutils toolchain with RV32IM
support or Clang, LLD and LLVM tools with RISC-V support.

```sh
git clone https://github.com/R-DSP-Core/SystolicArray.git
cd SystolicArray
make -C tb/verilator run-program PROGRAM=lenet5
```

The command builds both the simulator and firmware, runs inference, compares
the CPU and accelerated results, and validates 14 tensors. Look for
`FINAL RESULT: LeNet-5 PASS` and `[TENSOR VALIDATION] PASS`. Open
`build/observations/lenet5.html` for the execution trace.

Run `make -C tb/verilator run-all-programs` to also exercise hello, arithmetic,
memory and matmul. The legacy MMIO firmware targets a previous DMA interface.
See [the LeNet-5 software notes](docs/lenet5_software_implementation.md)
for the current XIF DMA layout and WS/OS scheduling.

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
