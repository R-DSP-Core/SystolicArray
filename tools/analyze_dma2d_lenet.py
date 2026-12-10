#!/usr/bin/env python3
"""汇总已保存的旧DMA/新2D DMA LeNet实测，保留独立校验和周期活动证据。"""
import argparse
import hashlib
import json
from pathlib import Path
import struct

ROOT=Path(__file__).resolve().parents[1]
MACS=281640

def read_run(root):
    runs=sorted((root/'lenet5').glob('*/performance.json'))
    if not runs:
        raise RuntimeError(f'没有已完成的LeNet实测：{root}')
    folder=runs[-1].parent
    result=json.loads((folder/'performance.json').read_text())
    if not result['tensor_validation_passed']:
        raise RuntimeError(f'张量校验失败：{folder}')
    mac=busy=dma=overlap=0
    with (folder/'cycles.bin').open('rb') as f:
        while block:=f.read(16*65536):
            for mask,pc,flags in struct.iter_unpack('<QII',block):
                mac+=mask.bit_count()
                busy+=bool(mask)
                dma+=bool(flags&1)
                overlap+=bool(mask) and bool(flags&1)
    npu=result['npu_cycles']
    result.update(capture=str(folder.relative_to(ROOT)),macs=MACS,
                  physical_mac_events=mac,mac_busy_cycles=busy,dma_busy_cycles=dma,
                  dma_mac_overlap_cycles=overlap,
                  physical_pe_utilization=mac/(64*npu),
                  busy_pe_utilization=mac/(64*busy) if busy else 0,
                  useful_mac_utilization=MACS/(64*npu),
                  effective_gops_at_assumed_200mhz=2*MACS*.2/npu,
                  inference_ms_at_assumed_200mhz=npu/200000)
    if (folder/'hardware.json').exists():
        result['hardware']=json.loads((folder/'hardware.json').read_text())
    return result

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root',type=Path,default=ROOT/'build/dma2d_integration')
    args=parser.parse_args();root=args.root.resolve()
    report={name:read_run(root/name) for name in ('baseline','current','release','os','stalls')}
    report['npu_cycle_reduction']=1-report['release']['npu_cycles']/report['baseline']['npu_cycles']
    report['npu_speed_improvement']=report['baseline']['npu_cycles']/report['release']['npu_cycles']-1
    report['frequency_note']='200MHz仅用于换算，没有重新综合或确认新版本Fmax/PPA。'
    report['robustness_settings']={'mem_seed':3735928559,'mem_max_latency':5,'mem_gnt_stall_pct':20,'dma_read_latency':20}
    files=['rtl/dma_2d.sv','rtl/spm_adapter.sv','rtl/spm_write_router.sv','rtl/systolic_scheduler.sv',
           'rtl/accelerator_ctl.sv','rtl/npu_perf_counter.sv','rtl/include/cv32e40x_pkg.sv',
           'tb/verilator/cv32e40x_verilator_top.sv','tb/verilator/sim_main.cpp',
           'test_program/src/lenet5.c','test_program/src/npu_dma_2d.h']
    report['source_sha256']={name:hashlib.sha256((ROOT/name).read_bytes()).hexdigest() for name in files}
    (root/'summary.json').write_text(json.dumps(report,indent=2,ensure_ascii=False)+'\n')
    for name in ('baseline','current','release','os','stalls'):
        r=report[name]
        print(f"{name}: CPU={r['cpu_cycles']} NPU={r['npu_cycles']} speedup={r['speedup']:.4f} PE={100*r['physical_pe_utilization']:.3f}% busy_PE={100*r['busy_pe_utilization']:.3f}%")
    print(f"NPU周期减少：{100*report['npu_cycle_reduction']:.3f}%；处理速度提升：{100*report['npu_speed_improvement']:.3f}%")

if __name__=='__main__':
    main()
