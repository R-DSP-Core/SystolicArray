#!/usr/bin/env python3
"""Extract area/timing and a documented vectorless power proxy."""
import json
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "synthesis/lib/NangateOpenCellLibrary_typical.lib"
RESULTS = ROOT / "synthesis/results"
FREQ_HZ = 300e6
VOLTAGE = 1.10
DATA_ACTIVITY = 0.10


def liberty_cells(path):
    cells = {}
    cell = pin = None
    cell_depth = pin_depth = None
    depth = 0
    for raw in path.read_text(errors="replace").splitlines():
        line = raw.strip()
        m = re.match(r"cell\s*\(([^)]+)\)\s*\{", line)
        if m and cell is None:
            cell = m.group(1).strip()
            cells[cell] = {"leak_nw": 0.0, "pins": {}}
            cell_depth = depth
        if cell is not None:
            m = re.match(r"pin\s*\(([^)]+)\)\s*\{", line)
            if m and pin is None:
                pin = m.group(1).strip()
                cells[cell]["pins"][pin] = {"dir": "", "cap_ff": 0.0}
                pin_depth = depth
            m = re.match(r"cell_leakage_power\s*:\s*([0-9.eE+-]+)", line)
            if m:
                cells[cell]["leak_nw"] = float(m.group(1))
            if pin is not None:
                m = re.match(r"direction\s*:\s*(\w+)", line)
                if m:
                    cells[cell]["pins"][pin]["dir"] = m.group(1)
                m = re.match(r"capacitance\s*:\s*([0-9.eE+-]+)", line)
                if m:
                    cells[cell]["pins"][pin]["cap_ff"] = float(m.group(1))
        opens, closes = raw.count("{"), raw.count("}")
        depth += opens - closes
        if pin is not None and depth == pin_depth:
            pin = pin_depth = None
        if cell is not None and depth == cell_depth:
            cell = cell_depth = None
    return cells


def metrics(design, lib):
    out = RESULTS / design
    log = (out / "yosys.log").read_text(errors="replace")
    area = float(re.findall(r"Chip area for module .*?:\s*([0-9.]+)", log)[-1])
    delay_ps = float(re.findall(r"Delay\s*=\s*([0-9.]+)\s*ps", log)[-1])
    net = json.loads((out / "netlist.json").read_text())
    top = next(name for name, obj in net["modules"].items()
               if str(obj.get("attributes", {}).get("top", "0")).endswith("1"))
    counts = Counter(c["type"].lstrip("\\") for c in net["modules"][top]["cells"].values())
    leak_nw = 0.0
    switched_ff = 0.0
    unknown = []
    for typ, count in counts.items():
        info = lib.get(typ)
        if info is None:
            unknown.append(typ)
            continue
        leak_nw += count * info["leak_nw"]
        for name, p in info["pins"].items():
            if p["dir"] == "input":
                activity = 1.0 if name in {"CK", "CLK", "CP"} else DATA_ACTIVITY
                switched_ff += count * p["cap_ff"] * activity
    dynamic_mw = switched_ff * 1e-15 * VOLTAGE**2 * FREQ_HZ * 1e3
    return area, delay_ps, 1e6 / delay_ps, leak_nw / 1e6, dynamic_mw, unknown


def main(names):
    lib = liberty_cells(LIB)
    print("design\tarea_um2\tdelay_ps\tfmax_MHz\tleakage_mW\tcap_dynamic_mW_300MHz")
    for name in names:
        try:
            vals = metrics(name, lib)
        except (FileNotFoundError, IndexError, StopIteration):
            continue
        print(f"{name}\t{vals[0]:.3f}\t{vals[1]:.2f}\t{vals[2]:.2f}"
              f"\t{vals[3]:.4f}\t{vals[4]:.4f}")


if __name__ == "__main__":
    main(sys.argv[1:] or ["cpu", "npu_compute", "npu_infra", "accelerator_ctl",
        "systolic_array", "systolic_controller", "pe", "scratchpad",
        "obi_mem_arbiter", "spm_write_router", "spm_adapter"])
