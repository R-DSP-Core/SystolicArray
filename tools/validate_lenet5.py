#!/usr/bin/env python3
"""Validate a completed LeNet run from its ELF symbols and little-endian RAM dump.
All CPU/NPU tensors are compared to an independent original-formula reference,
after simulation; firmware timing and its concise output are unaffected.
"""
import argparse
import json
from pathlib import Path
import shutil
import struct
import subprocess


def weight(layer, out, inner):
    return ((layer*131+out*17+inner*29+(out+3)*(inner+5)) & 0xffffffff) % 5-2


def bias(layer, out):
    return (layer*11+out*3) % 7-3


def quantize(value, shift):
    return 0 if value <= 0 else min(127, value >> shift)


def conv(data, width, channels, out_channels, layer, shift):
    out_width=width-4
    result=[]
    weights=[[weight(layer,c,k) for k in range(25*channels)] for c in range(out_channels)]
    for y in range(out_width):
        for x in range(out_width):
            window=[data[((y+dy)*width+x+dx)*channels+ch]
                    for dy in range(5) for dx in range(5) for ch in range(channels)]
            result.extend(quantize(bias(layer,c)+sum(a*b for a,b in zip(window,weights[c])),shift)
                          for c in range(out_channels))
    return result


def pool(data, width, channels):
    return [sum(data[((2*y+dy)*width+2*x+dx)*channels+c]
                for dy in range(2) for dx in range(2))//4
            for y in range(width//2) for x in range(width//2) for c in range(channels)]


def dense(data, size, layer, final=False):
    values=[bias(layer,c)+sum(a*weight(layer,c,k) for k,a in enumerate(data)) for c in range(size)]
    return values if final else [quantize(v,7) for v in values]


def validate(elf, ram):
    tool=next((shutil.which(name) for name in ['llvm-nm','riscv64-unknown-elf-nm','riscv32-unknown-elf-nm'] if shutil.which(name)),None)
    if tool is None:
        raise RuntimeError('No ELF symbol tool found')
    output=subprocess.check_output([tool,'-S','--defined-only',str(elf)],text=True)
    symbols={}
    for line in output.splitlines():
        parts=line.split()
        if len(parts)==4:
            symbols[parts[3]]=(int(parts[0],16),int(parts[1],16))
    memory=Path(ram).read_bytes()
    if len(memory) not in (65536, 131072, 2097152):
        raise ValueError('Expected a supported 64 KiB, 128 KiB or 2 MiB simulation memory dump')
    reference={}
    address,size=symbols['input_image']
    if size!=784:
        raise ValueError('Unexpected input image size')
    image=list(struct.unpack_from('<784b',memory,address))
    reference['conv1']=conv(image,28,1,6,1,4)
    reference['pool1']=pool(reference['conv1'],24,6)
    reference['conv2']=conv(reference['pool1'],12,6,16,2,7)
    reference['pool2']=pool(reference['conv2'],8,16)
    reference['fc1']=dense(reference['pool2'],120,3)
    reference['fc2']=dense(reference['fc1'],84,4)
    reference['fc3']=dense(reference['fc2'],10,5,True)
    results={}
    for name,expected in reference.items():
        for path in ['cpu','npu']:
            symbol=name+'_'+path
            address,size=symbols[symbol]
            fmt='i' if name=='fc3' else 'b'
            if size!=len(expected)*struct.calcsize(fmt):
                raise ValueError('Unexpected symbol size: '+symbol)
            actual=list(struct.unpack_from('<'+fmt*len(expected),memory,address))
            mismatch=[i for i,(x,y) in enumerate(zip(actual,expected)) if x!=y]
            results[symbol]=dict(elements=len(expected),mismatches=len(mismatch),
                                 first_mismatch=mismatch[0] if mismatch else None)
    return dict(passed=all(x['mismatches']==0 for x in results.values()),tensors=results,
                elements=sum(x['elements'] for x in results.values()),input_range=[min(image),max(image)],
                reference_logits=reference['fc3'])


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--elf',required=True,type=Path)
    parser.add_argument('--ram',required=True,type=Path)
    parser.add_argument('--output',type=Path)
    args=parser.parse_args()
    result=validate(args.elf,args.ram)
    if args.output:
        args.output.write_text(json.dumps(result,indent=2)+'\n')
    print(f"LeNet independent tensor validation: {'PASS' if result['passed'] else 'FAIL'} ({len(result['tensors'])} tensors, {result['elements']} elements)")
    raise SystemExit(0 if result['passed'] else 1)
