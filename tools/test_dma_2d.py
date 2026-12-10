#!/usr/bin/env python3
"""独立验证描述符DMA，避免与旧版rtl/dma.sv的同名模块冲突。"""
import argparse
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--depth', type=int, help='单独测试指定FIFO深度，需同时指定--burst')
    parser.add_argument('--outstanding', type=int, default=8, help='最多读在途burst数，范围1..8')
    parser.add_argument('--burst', type=int, help='单独测试指定最大burst拍数')
    args = parser.parse_args()
    if (args.depth is None) != (args.burst is None):
        parser.error('--depth和--burst必须同时指定')
    configs = [(args.depth, args.burst)] if args.depth is not None else [
        (2, 16), (64, 16), (1, 1), (64, 256), (512, 256)]
    for depth, burst in configs:
        if depth < 1 or not 1 <= burst <= 256 or not 1 <= args.outstanding <= 8:
            parser.error('depth须为正数，burst须在1..256之间，outstanding须在1..8之间')
        out = ROOT / 'build' / 'dma_2d_64_outstanding' / f'depth_{depth}_burst_{burst}_outstanding_{args.outstanding}'
        out.mkdir(parents=True, exist_ok=True)
        command = [
            'verilator', '--binary', '--timing', '--assert', '-j', '4', '-Wno-fatal',
            '--top-module', 'dma_2d_tb', '--Mdir', str(out / 'obj'), '-Irtl/include',
            f'-GFIFO_DEPTH={depth}', f'-GBURST_MAX={burst}', f'-GREAD_LIMIT={args.outstanding}',
            'rtl/include/cv32e40x_pkg.sv', 'rtl/axi4.sv', 'rtl/sync_fifo.sv',
            'rtl/dma_2d.sv', 'tb/verilator/dma_2d_tb.sv']
        with (out / 'build.log').open('w') as log:
            result = subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        if result.returncode:
            raise SystemExit(f'编译失败：{out / "build.log"}')
        with (out / 'run.log').open('w') as log:
            result = subprocess.run([str(out / 'obj' / 'Vdma_2d_tb')], cwd=ROOT,
                                    stdout=log, stderr=subprocess.STDOUT, timeout=60)
        if result.returncode:
            raise SystemExit(f'仿真失败：{out / "run.log"}')
        print(f'PASS depth={depth}, burst={burst}, outstanding={args.outstanding}: {out / "run.log"}', flush=True)


if __name__ == '__main__':
    main()
