#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
TOOLS_DIR=${OSS_CAD_SUITE:-/home/xwy/tools/oss-cad-suite}
YOSYS=${YOSYS:-$TOOLS_DIR/bin/yosys}
LIBERTY=${LIBERTY:-$ROOT_DIR/synthesis/lib/NangateOpenCellLibrary_typical.lib}
ABC_CONSTR=${ABC_CONSTR:-$ROOT_DIR/synthesis/abc.constr}
DESIGN=${1:?usage: run_synth.sh DESIGN}
OUT_DIR="$ROOT_DIR/synthesis/results/$DESIGN"
mkdir -p "$OUT_DIR"

common_pkg=(
  "$ROOT_DIR/rtl/include/cv32e40x_pkg.sv"
)
obi_if=("$ROOT_DIR/rtl/cv32e40x_if_c_obi.sv")
axi_lite_if=("$ROOT_DIR/rtl/axi4.sv")
xif_if=("$ROOT_DIR/rtl/cv32e40x_if_xif.sv")

case "$DESIGN" in
  cpu)
    TOP=cv32e40x_core
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR"/rtl/cv32e40x*.sv
             "$ROOT_DIR/bhv/cv32e40x_sim_clock_gate.sv")
    ;;
  npu_compute)
    TOP=npu_compute_top
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/pe.sv"
             "$ROOT_DIR/rtl/systolic_array.sv"
             "$ROOT_DIR/rtl/systolic_controller.sv"
             "$ROOT_DIR/rtl/scratchpad.sv"
             "$ROOT_DIR/synthesis/npu_compute_top.sv")
    ;;
  npu_infra)
    TOP=npu_infra_top
    SOURCES=("${common_pkg[@]}" "${obi_if[@]}" "${axi_lite_if[@]}"
             "$ROOT_DIR/rtl/cpu_data_router.sv" "$ROOT_DIR/rtl/obi_to_axi4_lite.sv"
             "$ROOT_DIR/rtl/dma.sv"
             "$ROOT_DIR/rtl/spm_write_router.sv"
             "$ROOT_DIR/rtl/spm_adapter.sv" "$ROOT_DIR/synthesis/npu_infra_top.sv")
    ;;
  systolic_array)
    TOP=systolic_array
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/pe.sv"
             "$ROOT_DIR/rtl/systolic_array.sv")
    ;;
  systolic_controller)
    TOP=systolic_controller
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/systolic_controller.sv")
    ;;
  pe)
    TOP=pe
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/pe.sv")
    ;;
  scratchpad)
    TOP=scratchpad
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/scratchpad.sv")
    ;;
  dma)
    TOP=dma
    SOURCES=("${common_pkg[@]}" "${obi_if[@]}" "${axi_lite_if[@]}"
             "$ROOT_DIR/rtl/dma.sv")
    ;;
  npu_perf_counter)
    TOP=npu_perf_counter
    SOURCES=("${axi_lite_if[@]}" "$ROOT_DIR/rtl/npu_perf_counter.sv")
    ;;
  accelerator_ctl)
    TOP=accelerator_ctl
    SOURCES=("${common_pkg[@]}" "${xif_if[@]}" "$ROOT_DIR/rtl/accelerator_ctl.sv")
    ;;
  cpu_data_router)
    TOP=cpu_data_router
    SOURCES=("${common_pkg[@]}" "${obi_if[@]}" "$ROOT_DIR/rtl/cpu_data_router.sv")
    ;;
  obi_mem_arbiter)
    TOP=obi_mem_arbiter
    SOURCES=("${common_pkg[@]}" "${obi_if[@]}" "$ROOT_DIR/rtl/obi_mem_arbiter.sv")
    ;;
  spm_write_router)
    TOP=spm_write_router
    SOURCES=("$ROOT_DIR/rtl/spm_write_router.sv")
    ;;
  spm_adapter)
    TOP=spm_adapter
    SOURCES=("${common_pkg[@]}" "$ROOT_DIR/rtl/spm_adapter.sv")
    ;;
  *)
    echo "unknown design: $DESIGN" >&2
    exit 2
    ;;
esac

YS="$OUT_DIR/synth.ys"
{
  printf 'read_liberty -lib %s\n' "$LIBERTY"
  printf 'read_slang --allow-toplevel-iface-ports --top %s -I %s/rtl/include' "$TOP" "$ROOT_DIR"
  printf ' %q' "${SOURCES[@]}"
  printf ' --keep-hierarchy\n'
  printf 'hierarchy -check -top %s\n' "$TOP"
  printf 'proc; flatten; opt; memory; opt\n'
  printf 'synth -noabc -top %s -flatten\n' "$TOP"
  printf 'dfflibmap -liberty %s\n' "$LIBERTY"
  printf 'abc -liberty %s -constr %s\n' "$LIBERTY" "$ABC_CONSTR"
  printf 'clean -purge\n'
  printf 'stat -liberty %s -top %s\n' "$LIBERTY" "$TOP"
  printf 'check -assert\n'
  printf 'write_verilog -noattr -noexpr -nodec %s/netlist.v\n' "$OUT_DIR"
  printf 'write_json %s/netlist.json\n' "$OUT_DIR"
} > "$YS"

"$YOSYS" -m slang -l "$OUT_DIR/yosys.log" "$YS"
