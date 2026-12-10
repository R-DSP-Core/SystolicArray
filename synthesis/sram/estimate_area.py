#!/usr/bin/env python3
"""Combine measured SRAM-SPM area with the existing integrated logic baseline."""
import hashlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT/'build/sram_evaluation'


def first(pattern, text):
    match = re.search(pattern, text, re.M)
    if not match:
        raise ValueError('Missing report field: '+pattern)
    return float(match[1])


def main():
    baseline = json.loads((ROOT/'build/int8_validation/ppa_metrics.json').read_text())
    modules = {}
    for width in (8, 32):
        directory = OUT/f'dc_spm{width}'
        area = (directory/'area.rpt').read_text()
        qor = (directory/'qor.rpt').read_text()
        audit = json.loads((directory/'summary.json').read_text())
        modules[str(width)] = dict(total_um2=first(r'^Total cell area:\s*([\d.]+)', area),
                                  macro_um2=first(r'^Macro/Black Box area:\s*([\d.]+)', area),
                                  macro_count=int(first(r'^Number of macros/black boxes:\s*(\d+)', area)),
                                  hold_violations=int(first(r'^\s*No. of Hold Violations:\s*(\d+)', qor)),
                                  **audit)
        assert modules[str(width)]['macro_count']==8
        assert audit['latches']==0
    old_spm = sum(baseline['partitions']['area_um2'][n] for n in ['a_spm_i','b_spm_i','c_spm_i'])
    new_spm = 2*modules['8']['total_um2']+modules['32']['total_um2']
    cpu = baseline['partitions']['area_um2']['core']
    old_npu = baseline['partitions']['npu_and_interconnect_area_um2']
    baseline_replacement_npu = old_npu-old_spm+new_spm
    scheduler_directory = OUT/'scheduler_current'
    scheduler = None
    adjustment = 0.0
    if (scheduler_directory/'SUCCESS').exists():
        scheduler_area = first(r'^Total cell area:\s*([\d.]+)', (scheduler_directory/'area.rpt').read_text())
        scheduler = dict(independent_area_um2=scheduler_area,
                         old_integrated_area_um2=baseline['partitions']['area_um2']['systolic_scheduler_i'])
        adjustment = scheduler_area-scheduler['old_integrated_area_um2']
    new_npu = baseline_replacement_npu+adjustment
    source_snapshot = json.loads((ROOT/'build/int8_validation/rtl_run_snapshot.json').read_text())
    differences = [p for p, digest in source_snapshot.items()
                   if hashlib.sha256((ROOT/p).read_bytes()).hexdigest()!=digest]
    result = dict(status='SPM synthesis measured; subsystem total is a hierarchy replacement estimate',
                  baseline_directory=baseline['directory'], measured_spm=modules,
                  original_spm_um2=old_spm, estimated_spm_um2=new_spm,
                  original_npu_um2=old_npu, estimated_npu_um2=new_npu,
                  estimated_cpu_npu_um2=new_npu+cpu,
                  baseline_replacement_npu_um2=baseline_replacement_npu,
                  current_scheduler=scheduler,
                  scheduler_estimate_adjustment_um2=adjustment,
                  spm_area_reduction_percent=100*(1-new_spm/old_spm),
                  npu_area_reduction_percent=100*(1-new_npu/old_npu),
                  baseline_rtl_differences=differences,
                  equivalence=(OUT/'equivalence.log').read_text().split('SRAM equivalence PASS: ')[1].splitlines()[0],
                  original_rtl_sha256=hashlib.sha256((ROOT/'rtl/scratchpad.sv').read_bytes()).hexdigest(),
                  limitation='No integrated SRAM remap, integrated STA, new power estimate or floorplan. '
                             'Only A/B/C SPM replaced; DMA/ACC/task FIFOs remain standard cells.')
    (OUT/'area_estimate.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))


if __name__ == '__main__':
    main()
