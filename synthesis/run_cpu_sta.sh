#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
OPENROAD_ROOT=${OPENROAD_ROOT:-/home/xwy/tools/openroad-26Q2/usr}
TCLREADLINE_DIR=/home/xwy/tools/openroad-26Q2/usr/lib/tcltk/x86_64-linux-gnu/tclreadline2.4.0
export LD_LIBRARY_PATH="$TCLREADLINE_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
mkdir -p "$ROOT_DIR/synthesis/results/cpu_sta"
# Slang/Yosys lowers interface members to escaped Verilog identifiers such as
# \\xif_issue_if.issue_req.  Flatten only those top-level names so the port
# spelling agrees with the supplied SDC; logic and timing arcs are unchanged.
sed -E 's/\\xif_([A-Za-z0-9_]+)\.([A-Za-z0-9_]+) /xif_\1_\2 /g' \
  "$ROOT_DIR/synthesis/results/cpu/netlist.v" \
  > "$ROOT_DIR/synthesis/results/cpu_sta/netlist_opensta.v"
sed \
  -e 's/\[list \$all_clock_ports /[concat $all_clock_ports /g' \
  -e 's/mimpid_i\*/mimpid_patch_i*/g' \
  -e 's/xif_result_if_result\* \\/xif_result_if_result \\/g' \
  "$ROOT_DIR/constraints/cv32e40x_core.sdc" \
  > "$ROOT_DIR/synthesis/results/cpu_sta/cv32e40x_core_opensta.sdc"
"$OPENROAD_ROOT/bin/sta" -no_splash -exit "$ROOT_DIR/synthesis/run_cpu_sta.tcl" \
  2>&1 | tee "$ROOT_DIR/synthesis/results/cpu_sta/opensta.log"
