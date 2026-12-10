#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export PROJECT_ROOT
export DC_BLOCK=${1:-system}
export DC_PERIOD_NS=${DC_PERIOD_NS:-5.0}
DC_CORNER=${DC_CORNER:-tt0p9v25c}
LIB_BASE=/opt/eda/pdk/TSMC28/logic/tcbn28hpcplusbwp40p140_180b/AN61001_20180509/TSMCHOME/digital/Front_End/timing_power_noise/NLDM/tcbn28hpcplusbwp40p140_180a
export DC_LIBRARY=${DC_LIBRARY:-$LIB_BASE/tcbn28hpcplusbwp40p140${DC_CORNER}.db}
export DC_OUT=${DC_OUT:-$PROJECT_ROOT/build/ppa/dc/${DC_CORNER}/${DC_BLOCK}_${DC_PERIOD_NS}ns}
[[ -f "$DC_LIBRARY" ]] || { echo "Missing library: $DC_LIBRARY" >&2; exit 2; }
mkdir -p "$DC_OUT"
# Each run owns its logs and WORK library, including tool-generated side files.
cd "$DC_OUT"
exec 9>.run.lock
flock -n 9 || { echo "This output directory is already in use" >&2; exit 2; }
DC_SCRIPT=run.tcl
if [[ ${DC_REPORT_ONLY:-0} == 1 ]]; then
  [[ -f mapped.ddc ]] || { echo "No mapped.ddc to report" >&2; exit 2; }
  DC_SCRIPT=refresh_reports.tcl
fi
rm -f SUCCESS
if [[ -f dc.log ]]; then mv dc.log "dc.previous.$(date +%Y%m%d_%H%M%S).log"; fi
python3 - <<'PYMANIFEST'
import hashlib, json, os
from pathlib import Path
root = Path(os.environ['PROJECT_ROOT'])
paths = list((root/'rtl').rglob('*.sv')) + list((root/'synthesis/dc').glob('*')) + list((root/'synthesis/sram').glob('*.sv')) + [root/'tb/verilator/cv32e40x_verilator_top.sv', root/'tb/verilator/cv32e40x_verilator.flist']
manifest = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths if p.is_file()}
sram_dir = Path(os.environ.get('DC_SRAM_DIR', str(root/'build/dc_dma2d_20261118/sram_compiler')))
macros = {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in sram_dir.glob('*/NLDM/*tt0p9v25c.db')} if os.environ.get('DC_SPM_SRAM') == '1' else {}
Path('report_input_manifest.json' if os.environ.get('DC_REPORT_ONLY') == '1' else 'input_manifest.json').write_text(json.dumps(dict(block=os.environ['DC_BLOCK'], period_ns=os.environ['DC_PERIOD_NS'], library=os.environ['DC_LIBRARY'], report_only=os.environ.get('DC_REPORT_ONLY','0'), spm_sram=os.environ.get('DC_SPM_SRAM','0'), macro_libraries=macros, files=manifest), indent=2)+'\n')
PYMANIFEST
if ! "${DC_SHELL:-dc_shell}" -no_gui -f "$PROJECT_ROOT/synthesis/dc/$DC_SCRIPT" > dc.log 2>&1; then
  tail -70 dc.log >&2
  exit 1
fi
if [[ ! -f SUCCESS ]] || rg -q '^Error:' dc.log; then
  tail -70 dc.log >&2
  exit 1
fi
printf 'Reports: %s\n' "$DC_OUT"
