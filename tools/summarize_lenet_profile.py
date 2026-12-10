#!/usr/bin/env python3
"""解析独立诊断构建的逐层计时；不将诊断周期冒充正式基准。"""
import argparse
import json
from pathlib import Path
import re

LAYERS = ('Conv1', 'Conv2', 'FC1', 'FC2', 'FC3')
PARTS = ('input packing', 'DMA wait', 'commands', 'task wait',
         'weight preparation', 'postprocess')


def summarize(path):
    text = Path(path).read_text()
    if 'FINAL RESULT: LeNet-5 PASS' not in text or '[TENSOR VALIDATION] PASS' not in text:
        raise ValueError('需要成功仿真并通过主机张量校验的完整日志')
    def read(label):
        match = re.search(r'^' + re.escape(label) + r':\s*(\d+)\s*$', text, re.M)
        if not match:
            raise ValueError(f'缺少字段: {label}; 请启用LENET_DIAGNOSTICS和LENET_LAYER_PROFILE')
        return int(match[1])
    layers = {}
    for layer in LAYERS:
        parts = {part: read(layer + ' ' + part) for part in PARTS}
        total = read(layer + ' cycles')
        residual = total - sum(parts.values())
        if residual < 0:
            raise ValueError(f'{layer}: 类别计时发生重复或日志不一致')
        layers[layer] = dict(cycles=total, parts=parts, other_cycles=residual)
    return dict(log=str(Path(path).resolve()), diagnostic_only=True,
                cpu_cycles=read('CPU inference cycles'), npu_cycles=read('NPU inference cycles'),
                layers=layers, pool1_cycles=read('Pool1 cycles'), pool2_cycles=read('Pool2 cycles'),
                notes=['计时插桩和代码布局会改变周期，正式性能使用无诊断构建',
                       'DMA wait是CPU等待时间，不等于DMA引擎全部忙周期',
                       'other包含偏置初始化、FC输入整理、循环控制和计时开销；硬件重叠量另用被动监视器统计'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    result = summarize(args.log)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print('layer,total,packing,dma_wait,commands,task_wait,weights,postprocess,other')
    for name, layer in result['layers'].items():
        print(','.join(map(str, [name, layer['cycles'], *layer['parts'].values(), layer['other_cycles']])))


if __name__ == '__main__':
    main()
