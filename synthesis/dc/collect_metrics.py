#!/usr/bin/env python3
"""Collect actual DC reports. Missing/failed integrated PPA stays null."""
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / 'build/ppa'
NUMBER = r'[-+]?\d+(?:\.\d*)?(?:[eE][-+]?\d+)?'


def first(pattern, text):
    m = re.search(pattern, text, re.M)
    return float(m.group(1)) if m else None


def collect(directory):
    log = (directory / 'dc.log').read_text(errors='replace')
    errors = [s for s in log.splitlines() if s.startswith(('Error:', 'FATAL:'))]
    result = dict(directory=str(directory.relative_to(ROOT)), errors=errors,
                  status='mapped' if (directory/'SUCCESS').exists() and not errors else 'blocked')
    if result['status'] != 'mapped':
        return result
    area = (directory/'area.rpt').read_text()
    qor = (directory/'qor.rpt').read_text()
    power = (directory/'power.rpt').read_text()
    result.update(area_um2=first(r'^Total cell area:\s*('+NUMBER+')', area),
                  sequential_cells=int(first(r'^Number of sequential cells:\s*('+NUMBER+')', area)),
                  setup_violating_paths=int(first(r'^\s*No. of Violating Paths:\s*('+NUMBER+')', qor)),
                  hold_violating_paths=int(first(r'^\s*No. of Hold Violations:\s*('+NUMBER+')', qor)))
    timing_json = directory/'timing.json'
    if timing_json.exists():
        result.update(json.loads(timing_json.read_text()))
    else:
        result['period_ns'] = float(directory.name.rsplit('_', 1)[1][:-2])
        result['worst_setup_slack_ns'] = first(r'^\s*Critical Path Slack:\s*('+NUMBER+')', qor)
    # The first hierarchy row gives total; its label can wrap to a separate line.
    table = power.split('Hierarchy', 1)[1]
    for line in table.splitlines():
        values = re.findall(NUMBER, line)
        if len(values) >= 5 and float(values[-1]) == 100.0:
            switch, internal, leak, total, _ = map(float, values[-5:])
            result.update(vectorless_switching_mw=switch, vectorless_internal_mw=internal,
                          leakage_uw=leak/1000, vectorless_total_mw=total)
            break
    domain = directory/'domain_timing.json'
    if domain.exists():
        result['domain_register_setup_slack_ns'] = json.loads(domain.read_text())
    audit = directory/'sequential_audit.json'
    if audit.exists():
        result.update(json.loads(audit.read_text()))
    assert 'vectorless_total_mw' in result, directory
    return result


def main():
    reports = {}
    for directory in sorted((BASE/'dc').glob('*/*')):
        if (directory/'dc.log').exists():
            reports[str(directory.relative_to(BASE/'dc'))] = collect(directory)
    integrated = reports.get('tt0p9v25c/system_5.0ns')
    if not integrated or integrated['status'] != 'mapped':
        integrated = None
    partitions = None
    if integrated:
        area_text = (ROOT/integrated['directory']/'area.rpt').read_text()
        power_text = (ROOT/integrated['directory']/'power.rpt').read_text().split('Hierarchy',1)[1]
        names = ['core', 'systolic_array_i', 'systolic_scheduler_i', 'acc_adapter_i', 'a_spm_i', 'b_spm_i', 'c_spm_i', 'dma_i', 'accelerator_ctl_i', 'perf_counter_i', 'cpu_data_router_i', 'dma_cfg_bridge_i', 'perf_cfg_bridge_i', 'spm_write_router_i', 'a_spm_adapter_i', 'b_spm_adapter_i', 'c_spm_adapter_i']
        areas = {name: first(r'^'+re.escape(name)+r'\s+('+NUMBER+')', area_text) for name in names}
        powers = {}
        for name in names:
            pattern = r'^  '+re.escape(name)+r' \([^\n]+\)\s*\n?\s*('+NUMBER+r')\s+('+NUMBER+r')\s+('+NUMBER+r')\s+('+NUMBER+r')\s+'
            match = re.search(pattern, power_text, re.M)
            if match:
                sw, internal, leakage, total = map(float, match.groups())
                powers[name] = dict(switching_mw=sw, internal_mw=internal, leakage_uw=leakage/1000, total_mw=total)
        partitions = dict(area_um2=areas, vectorless_power=powers)
        if areas['core'] is not None:
            partitions['npu_and_interconnect_area_um2'] = integrated['area_um2']-areas['core']
        if 'core' in powers:
            partitions['npu_and_interconnect_vectorless_total_mw'] = integrated['vectorless_total_mw']-powers['core']['total_mw']
    result = dict(partitions=partitions, dc=reports, integrated_cpu_npu_ppa=integrated,
                  integrated_status='mapped; inspect setup/hold and power assumptions' if integrated else 'blocked; independent block results only',
                  activity=json.loads((BASE/'activity_passive.json').read_text()),
                  workload=json.loads((BASE/'runtime.json').read_text()),
                  random_workload=json.loads((BASE/'runtime_random.json').read_text()) if (BASE/'runtime_random.json').exists() else None)
    (BASE/'metrics.json').write_text(json.dumps(result, indent=2)+'\n')
    lines = ['| 模块 / corner | 周期 ns | 面积 µm² | Setup slack ns | Hold 违例数 | Vectorless功耗 mW | 漏电 µW |',
             '|---|---:|---:|---:|---:|---:|---:|']
    for name, r in reports.items():
        if r['status'] != 'mapped':
            continue
        lines.append(f"| {name} | {r['period_ns']:g} | {r['area_um2']:,.1f} | {r['worst_setup_slack_ns']:.4f} | {r['hold_violating_paths']} | {r['vectorless_total_mw']:.4g} | {r['leakage_uw']:.4g} |")
    (BASE/'dc_metrics.md').write_text('\n'.join(lines)+'\n')
    print('\n'.join(lines))

if __name__ == '__main__':
    main()
