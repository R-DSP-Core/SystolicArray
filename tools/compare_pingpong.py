#!/usr/bin/env python3
"""Build and compare an identical serial/ping-pong WS workload, including HTML."""
import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def run(command, log):
    with log.open('w') as stream:
        subprocess.run([str(x) for x in command], cwd=ROOT, stdout=stream,
                       stderr=subprocess.STDOUT, check=True)


def measure(capture, elf):
    log = (capture / 'simulation.log').read_text()
    if 'PINGPONG PASS: 1024 results, 128 tasks, 65536 MACs' not in log:
        raise ValueError(f'Numerical validation did not pass: {capture}')
    nm = shutil.which('llvm-nm') or shutil.which('riscv64-unknown-elf-nm')
    if not nm:
        raise RuntimeError('llvm-nm or riscv64-unknown-elf-nm is required')
    symbols = subprocess.check_output([nm, str(elf)], text=True)
    pcs = [int(re.search(r'^([0-9a-fA-F]+)\s+\w\s+' + name + r'$', symbols,
                         re.M)[1], 16)
           for name in ['pingpong_measure_begin', 'pingpong_measure_end']]
    records = list(struct.iter_unpack('<QII', (capture / 'cycles.bin').read_bytes()))
    bounds = [[i for i, (_, pc, flags) in enumerate(records)
               if pc == target and flags & 32] for target in pcs]
    if any(len(hits) != 1 for hits in bounds):
        raise ValueError(f'Expected exactly one retired begin/end marker: {bounds}')
    start, end = bounds[0][0], bounds[1][0]
    assert end > start
    totals = dict(macs=0, mac_busy_cycles=0, dma_cycles=0, scheduler_cycles=0,
                  dma_scheduler_overlap_cycles=0, dma_mac_overlap_cycles=0)
    for mask, _, flags in records[start:end]:
        totals['macs'] += mask.bit_count()
        totals['mac_busy_cycles'] += bool(mask)
        totals['dma_cycles'] += bool(flags & 1)
        totals['scheduler_cycles'] += bool(flags & 2)
        totals['dma_scheduler_overlap_cycles'] += (flags & 3) == 3
        totals['dma_mac_overlap_cycles'] += bool(mask) and bool(flags & 1)
    assert totals['macs'] == 65536, totals
    # No arithmetic may escape the selected interval.
    assert sum(mask.bit_count() for mask, _, _ in records) == totals['macs']
    elapsed = int(re.search(r'BENCH cycles:\s*(\d+)', log)[1])
    return dict(capture=str(capture.relative_to(ROOT)), validation='PASS 1024 elements',
                firmware_cycles=elapsed, observed_cycles=end-start, **totals,
                overall_pe_utilization=totals['macs']/(64*(end-start)),
                busy_pe_utilization=totals['macs']/(64*totals['mac_busy_cycles']),
                mac_duty_cycle=totals['mac_busy_cycles']/(end-start))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--simulator', type=Path, required=True)
    parser.add_argument('--output-root', type=Path, default=ROOT/'build/pingpong_case')
    args = parser.parse_args()
    output = args.output_root.resolve()
    directory = output / datetime.now().strftime('%Y%m%d_%H%M%S_%f')
    directory.mkdir(parents=True)
    results = {}
    timings = {'ideal': ['+mem_seed=1', '+mem_max_latency=1', '+mem_gnt_stall_pct=0'],
               'random_obi': ['+mem_seed=3735928559', '+mem_max_latency=3',
                              '+mem_gnt_stall_pct=20']}
    for mode, flag in [('serial', 0), ('pingpong', 1)]:
        firmware = directory / ('firmware_' + mode)
        run(['make', '-C', ROOT/'test_program', 'PROGRAM=npu_pingpong',
             'WORK_DIR=' + str(firmware), 'BIN_DIR=' + str(firmware),
             f'EXTRA_CPPFLAGS=-DCASE_PINGPONG={flag}'], directory / (mode+'_build.log'))
        for timing, extra in timings.items():
            name = mode + '_' + timing
            print(f'Running {name} ...', flush=True)
            run([sys.executable, ROOT/'tools/npu_monitor/run_program.py',
                 '--simulator', args.simulator.resolve(), '--program', name,
                 '--firmware', firmware/'npu_pingpong.hex',
                 '--elf', firmware/'npu_pingpong.elf',
                 '--output-root', directory/'observations', '--',
                 '+timeout_cycles=1500000', *extra], directory / (name+'_run.log'))
            capture = sorted((directory/'observations'/name).iterdir())[-1]
            results[name] = measure(capture, firmware/'npu_pingpong.elf')
    comparisons = {}
    for timing in timings:
        a, b = [results[m+'_'+timing] for m in ['serial', 'pingpong']]
        assert a['macs'] == b['macs'] and a['mac_busy_cycles'] == b['mac_busy_cycles']
        assert a['dma_scheduler_overlap_cycles'] == 0
        assert b['dma_scheduler_overlap_cycles'] > 0, 'No measured overlap'
        comparisons[timing] = dict(speedup=a['firmware_cycles']/b['firmware_cycles'],
            cycle_reduction_percent=100*(1-b['firmware_cycles']/a['firmware_cycles']),
            overall_utilization_increase_percent=100*(b['overall_pe_utilization']/a['overall_pe_utilization']-1))
    report = dict(results=results, comparisons=comparisons,
                  workload={'chunks':8, 'rows_per_chunk':128, 'm':8, 'n':8, 'k':8,
                            'tasks':128, 'macs':65536, 'a_dma_bytes':8192,
                            'c_output_bytes':4096, 'cpu_packing_timed':False},
                  note='Random timing affects CPU OBI only; DMA AXI remains ideal. '
                       'Utilization uses exact retired-PC observer interval; CSR cycle '
                       'timing excludes a few marker/readout instructions.')
    encoded = json.dumps(report, indent=2)+'\n'
    (directory/'summary.json').write_text(encoded)
    (output/'summary.json').write_text(encoded)
    lines = ['# A-SPM ping-pong 对比', '',
             '| 时序 / 模式 | CSR周期 | 观测窗口周期 | 整段PE利用率 | 忙时PE利用率 | DMA/调度重叠周期 | DMA/乘加重叠周期 |',
             '|---|---:|---:|---:|---:|---:|---:|']
    for name, r in results.items():
        lines.append(f"| {name} | {r['firmware_cycles']} | {r['observed_cycles']} | "
                     f"{r['overall_pe_utilization']:.3%} | {r['busy_pe_utilization']:.3%} | "
                     f"{r['dma_scheduler_overlap_cycles']} | {r['dma_mac_overlap_cycles']} |")
    for timing, c in comparisons.items():
        lines += ['', f"{timing}: {c['speedup']:.4f}×，周期减少{c['cycle_reduction_percent']:.3f}%。"]
    lines += ['', report['note'], '', '每次运行的HTML、源码、逐周期记录及构建日志均保存在本目录。']
    markdown = '\n'.join(lines)+'\n'
    (directory/'comparison.md').write_text(markdown)
    (output/'comparison.md').write_text(markdown)
    print(markdown)
    print('Artifacts: ' + str(directory))


if __name__ == '__main__':
    main()
