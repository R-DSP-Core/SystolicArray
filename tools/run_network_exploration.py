#!/usr/bin/env python3
"""原32位MMIO DMA下的B容量和缩减网络对照，完整保留每次固件和观察文件。"""
import argparse,json,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'build/network_exploration'
VARIANTS={'b2':(256,[]),'b32':(4096,[]),'b32_profile':(4096,['-DBENCH_PROFILE=1']),
          'b2_scalar':(256,['-DBENCH_FAST_PACK=0']),
          'b32_scalar':(4096,['-DBENCH_FAST_PACK=0']),
          'b32_profile_scalar':(4096,['-DBENCH_FAST_PACK=0','-DBENCH_PROFILE=1']),
          'b32_fast_pack':(4096,['-DBENCH_FAST_PACK=1']),
          'b32_fast_pack_profile':(4096,['-DBENCH_FAST_PACK=1','-DBENCH_PROFILE=1']),
          'b32_fast_pack_dw_cpu':(4096,['-DBENCH_FAST_PACK=1','-DBENCH_DEPTHWISE_CPU=1']),
          'b32_os':(4096,['-DBENCH_FORCE_FLOW=0']), 'b32_ws':(4096,['-DBENCH_FORCE_FLOW=1']),
          'b32_dw_cpu':(4096,['-DBENCH_DEPTHWISE_CPU=1'])}

def run(argv,log):
    log.parent.mkdir(parents=True,exist_ok=True)
    with log.open('w') as f:r=subprocess.run(list(map(str,argv)),cwd=ROOT,stdout=f,stderr=subprocess.STDOUT)
    if r.returncode:raise RuntimeError(f'Command failed ({r.returncode}): {log}')

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--variants',nargs='+',choices=VARIANTS,default=['b2','b32'])
    p.add_argument('--programs',nargs='+',default=['lenet5','resnet50_small','alexnet_small','mobilenet_small'])
    p.add_argument('--skip-hardware-build',action='store_true')
    a=p.parse_args()
    run(['python3','tools/generate_network_bench.py'],OUT/'models.build.log')
    built=set()
    for variant in a.variants:
        rows,extra=VARIANTS[variant];sim=OUT/('sim_b32' if rows==4096 else 'sim_b2')/'Vcv32e40x_verilator_top'
        if not a.skip_hardware_build and rows not in built:
            run(['make','-C','tb/verilator','build','PPA_MONITOR=1',f'B_SPM_DEPTH={rows}',f'BUILD_DIR={sim.parent}'],OUT/f'build_b{rows//128}.log');built.add(rows)
        for program in a.programs:
            if program=='lenet5' and variant not in ['b2','b32']:continue
            work=OUT/'software'/variant/program;binary=OUT/'bin'/variant
            flags=[f'-DLENET_B_SPM_ROWS={rows}'] if program=='lenet5' else [f'-DBENCH_B_ROWS={rows}']+extra
            run(['make','-C','test_program',f'PROGRAM={program}',f'WORK_DIR={work}',f'BIN_DIR={binary}',f'EXTRA_CPPFLAGS={" ".join(flags)}'],OUT/f'{program}.{variant}.build.log')
            print(f'RUN {program} {variant}',flush=True)
            run(['python3','tools/npu_monitor/run_program.py','--simulator',sim,'--program',program,
                 '--firmware',binary/f'{program}.hex','--elf',work/f'{program}.elf',
                 '--output-root',OUT/variant,'--','+timeout_cycles=300000000',
                 f'+ppa_stats={OUT}/{program}.{variant}.ppa.json'],OUT/f'{program}.{variant}.run.log')
            print(f'PASS {program} {variant}',flush=True)

if __name__=='__main__':main()
