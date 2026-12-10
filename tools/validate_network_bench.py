#!/usr/bin/env python3
"""通过ELF定位全部中间张量，与独立Python整数算子逐元素比较。"""
import json,shutil,subprocess
from pathlib import Path

def reference(model):
    tensors=model['tensors'];first=tensors[0]
    values=[[(i*13+7)%17-8 for i in range(first['h']*first['w']*first['c'])]]
    def quant(x,shift,relu): return max(0 if relu else -128,min(127,x>>shift))
    for o in model['ops']:
        src=tensors[o['src']];dst=tensors[o['dst']];data=values[o['src']];result=[]
        if o['kind']==0:
            cg=src['c']//o['groups'];ng=dst['c']//o['groups'];nt=(ng+7)//8
            weights=model['weights'][o['wid']];bias=model['biases'][o['wid']]
            for y in range(dst['h']):
                for x in range(dst['w']):
                    for out in range(dst['c']):
                        group=out//ng;n=out%ng;total=bias[out];inner=0
                        for dy in range(o['k']):
                            for dx in range(o['k']):
                                iy=y*o['stride']+dy-o['pad'];ix=x*o['stride']+dx-o['pad']
                                for c in range(cg):
                                    a=data[(iy*src['w']+ix)*src['c']+group*cg+c] if 0<=iy<src['h'] and 0<=ix<src['w'] else 0
                                    w=weights[(group*nt+n//8)*o['kp']*8+inner*8+n%8]
                                    total+=a*w;inner+=1
                        result.append(quant(total,o['shift'],o['relu']))
        elif o['kind']==3:result=[quant(a+b,1,True) for a,b in zip(data,values[o['other']])]
        elif o['kind']==2:
            count=src['h']*src['w']
            for c in range(src['c']):
                total=sum(data[c::src['c']]);result.append(total//count if total>=0 else -((-total)//count))
        else:
            for y in range(dst['h']):
                for x in range(dst['w']):
                    for c in range(dst['c']):
                        items=[]
                        for dy in range(o['k']):
                            for dx in range(o['k']):
                                iy=y*o['stride']+dy-o['pad'];ix=x*o['stride']+dx-o['pad']
                                if 0<=iy<src['h'] and 0<=ix<src['w']:items.append(data[(iy*src['w']+ix)*src['c']+c])
                        result.append(max(items,default=-128))
        assert len(result)==dst['h']*dst['w']*dst['c'];values.append(result)
    return values

def validate(elf,ram,program):
    from generate_network_bench import make_graph
    saved=Path(ram).parent/'model.json'
    model=json.loads(saved.read_text()) if saved.exists() else make_graph(program).manifest()
    expected=reference(model)
    tool=next((shutil.which(n) for n in ['llvm-nm','riscv64-unknown-elf-nm'] if shutil.which(n)),None)
    if not tool:raise RuntimeError('ELF symbol tool missing')
    syms={}
    for line in subprocess.check_output([tool,'-S','--defined-only',str(elf)],text=True).splitlines():
        p=line.split()
        if len(p)==4:syms[p[3]]=(int(p[0],16),int(p[1],16))
    memory=Path(ram).read_bytes();results={};elements=0
    for engine in ['cpu','npu']:
        base,size=syms[engine+'_arena']
        for i,(t,want) in enumerate(zip(model['tensors'],expected)):
            offset=base+t['offset'];actual=[x if x<128 else x-256 for x in memory[offset:offset+len(want)]]
            mismatch=[j for j,(a,b) in enumerate(zip(actual,want)) if a!=b]
            if len(actual)!=len(want):raise ValueError('Incomplete RAM dump')
            results[f'{engine}_{i}']=dict(elements=len(want),mismatches=len(mismatch),first_mismatch=mismatch[0] if mismatch else None)
            elements+=len(want)
    return dict(passed=all(x['mismatches']==0 for x in results.values()),elements=elements,tensors=results,reference_output=expected[-1],macs=model['macs'])
