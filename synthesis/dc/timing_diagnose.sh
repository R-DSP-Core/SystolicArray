#!/usr/bin/env bash
# 定向报告已映射设计；工艺库直接复用原输入清单。
set -euo pipefail
project_root=$(cd "$(dirname "$0")/../.." && pwd)
export DC_OUT=${DC_OUT:-$project_root/build/timing_b32_20261114/system_5ns}
[[ -f "$DC_OUT/mapped.ddc" ]] || { echo "Missing $DC_OUT/mapped.ddc; finish synthesis first" >&2; exit 2; }
export DC_LIBRARY=${DC_LIBRARY:-$(python3 - "$DC_OUT/input_manifest.json" <<'PY'
import json,sys
print(json.load(open(sys.argv[1]))['library'])
PY
)}
[[ -f "$DC_LIBRARY" ]] || { echo "Missing library $DC_LIBRARY" >&2; exit 2; }
export DC_MACRO_LIBRARIES=$(python3 - "$DC_OUT/input_manifest.json" <<'PY'
import json,sys
print('\n'.join(json.load(open(sys.argv[1])).get('macro_libraries',{})))
PY
)
mkdir -p "$DC_OUT/focused_timing"
rm -f "$DC_OUT/focused_timing/SUCCESS"
cd "$DC_OUT"
"${DC_SHELL:-dc_shell}" -no_gui -f "$project_root/synthesis/dc/timing_diagnose.tcl" > focused_timing/dc.log 2>&1
if [[ ! -f focused_timing/SUCCESS ]] || rg -q '^Error:|^FATAL:' focused_timing/dc.log; then
    tail -40 focused_timing/dc.log >&2
    exit 1
fi
printf 'Focused timing reports: %s/focused_timing\n' "$DC_OUT"
