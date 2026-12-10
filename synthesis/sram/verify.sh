#!/usr/bin/env bash
# 使用未经修改的厂商UNIT_DELAY模型，逐周期比较三个当前SPM规格。
set -euo pipefail
project_root=$(cd "$(dirname "$0")/../.." && pwd)
export PROJECT_ROOT=$project_root
export DC_SRAM_DIR=${DC_SRAM_DIR:-$project_root/build/dc_dma2d_20261118/sram_compiler}
export SRAM_TEST_OUT=${SRAM_TEST_OUT:-$project_root/build/sram_validation_current}
mkdir -p "$SRAM_TEST_OUT"
python3 - <<'PY'
import os
from pathlib import Path
root=Path(os.environ['PROJECT_ROOT']);out=Path(os.environ['SRAM_TEST_OUT']);comp=Path(os.environ['DC_SRAM_DIR'])
models=sorted(comp.glob('*/VERILOG/*_tt0p9v25c.v'))
if len(models)!=3:
    raise SystemExit('Need 256x8, 256x32 and 2048x8 TT vendor Verilog models')
files=[root/'rtl/include/cv32e40x_pkg.sv',root/'rtl/scratchpad.sv',root/'synthesis/sram/scratchpad_sram_tsmc28.sv',*models,root/'synthesis/sram/scratchpad_sram_tb.sv']
(out/'sim.f').write_text('\n'.join(str(p) for p in files)+'\n')
PY
cd "$SRAM_TEST_OUT"
if ! vcs -full64 -sverilog +define+UNIT_DELAY -timescale=1ns/1ps -f sim.f \
    -top scratchpad_sram_tb -Mdir="$SRAM_TEST_OUT/vcs_obj" -o "$SRAM_TEST_OUT/simv" > build.log 2>&1; then
    tail -40 build.log;exit 1
fi
if ! "$SRAM_TEST_OUT/simv" > equivalence.log 2>&1; then tail -40 equivalence.log;exit 1;fi
rg 'SRAM.*PASS' equivalence.log
