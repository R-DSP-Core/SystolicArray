#!/usr/bin/env python3
"""生成明确缩减的整数网络：静态合成权重、拓扑及主机校验清单。"""
from pathlib import Path
import argparse, json, math

ROOT = Path(__file__).resolve().parents[1]

class Graph:
    def __init__(self, name, size, channels):
        self.name=name; self.tensors=[]; self.ops=[]; self.weights=[]; self.biases=[]
        self.tensor(size,size,channels)
    def tensor(self,h,w,c):
        offset=0 if not self.tensors else (self.tensors[-1]['offset']+self.tensors[-1]['h']*self.tensors[-1]['w']*self.tensors[-1]['c']+63)//64*64
        self.tensors.append(dict(h=h,w=w,c=c,offset=offset)); return len(self.tensors)-1
    def conv(self,src,cout,k=1,stride=1,pad=0,groups=1,relu=True,label='conv'):
        t=self.tensors[src]; cin=t['c']; h=(t['h']+2*pad-k)//stride+1; w=(t['w']+2*pad-k)//stride+1
        assert cin%groups==0 and cout%groups==0 and min(h,w)>0
        dst=self.tensor(h,w,cout); inner=k*k*(cin//groups); kp=(inner+7)//8*8; ng=(cout//groups+7)//8
        wid=len(self.weights); b=[]
        for g in range(groups):
            for n in range(ng):
                for j in range(kp):
                    for lane in range(8):
                        out=g*(cout//groups)+n*8+lane
                        b.append(((wid*131+out*17+j*29+(out+3)*(j+5))%5-2) if j<inner and n*8+lane<cout//groups else 0)
        bias=[(wid*11+i*3)%17-8 for i in range(cout)]
        self.weights.append(b); self.biases.append(bias)
        self.ops.append(dict(kind=0,src=src,other=0,dst=dst,k=k,stride=stride,pad=pad,groups=groups,relu=int(relu),shift=max(1,(inner.bit_length()-1)//2),wid=wid,kp=kp,label=label,macs=h*w*cout*inner))
        return dst
    def unary(self,kind,src,k=1,stride=1,pad=0,other=0,label=''):
        t=self.tensors[src]
        if kind==2: h=w=1
        elif kind==3: h=t['h'];w=t['w']
        else: h=(t['h']+2*pad-k)//stride+1;w=(t['w']+2*pad-k)//stride+1
        dst=self.tensor(h,w,t['c']); self.ops.append(dict(kind=kind,src=src,other=other,dst=dst,k=k,stride=stride,pad=pad,groups=1,relu=1,shift=1,wid=-1,kp=0,label=label,macs=0));return dst
    def manifest(self):
        return dict(name=self.name,scope='scaled synthetic integer benchmark; not ImageNet accuracy',tensors=self.tensors,ops=self.ops,weights=self.weights,biases=self.biases,macs=sum(o['macs'] for o in self.ops),logical_weights=sum(self.tensors[o['dst']]['c']*o['k']**2*(self.tensors[o['src']]['c']//o['groups']) for o in self.ops if o['kind']==0),packed_weight_bytes=sum(map(len,self.weights)))

def make_graph(name):
    if name=='resnet50_small':
        g=Graph(name,32,3);x=g.conv(0,4,7,2,3,label='stem');x=g.unary(1,x,3,2,1,label='maxpool')
        for stage,(planes,count) in enumerate(zip([4,8,16,32],[3,4,6,3])):
            for block in range(count):
                shortcut=x;s=2 if stage and block==0 else 1
                a=g.conv(x,planes,label=f's{stage+1}b{block+1}_reduce')
                a=g.conv(a,planes,3,s,1,label=f's{stage+1}b{block+1}_spatial')
                a=g.conv(a,planes*4,relu=False,label=f's{stage+1}b{block+1}_expand')
                if g.tensors[shortcut]['c']!=planes*4 or s!=1:shortcut=g.conv(shortcut,planes*4,1,s,relu=False,label=f's{stage+1}_projection')
                x=g.unary(3,a,other=shortcut,label=f's{stage+1}b{block+1}_add')
        x=g.unary(2,x,label='global_average');g.conv(x,10,relu=False,label='classifier')
    elif name=='alexnet_small':
        g=Graph(name,64,3);x=g.conv(0,8,11,4,2,label='conv1');x=g.unary(1,x,3,2,label='pool1')
        x=g.conv(x,24,5,1,2,label='conv2');x=g.unary(1,x,3,2,label='pool2')
        x=g.conv(x,48,3,1,1,label='conv3');x=g.conv(x,32,3,1,1,label='conv4');x=g.conv(x,32,3,1,1,label='conv5')
        x=g.unary(1,x,3,2,label='pool5');x=g.unary(2,x,label='global_average')
        x=g.conv(x,128,label='fc1');x=g.conv(x,128,label='fc2');g.conv(x,10,relu=False,label='fc3')
    elif name=='mobilenet_small':
        g=Graph(name,32,3);x=g.conv(0,8,3,2,1,label='stem')
        for i,(out,s) in enumerate([(8,1),(16,2),(16,1),(32,2),(32,1)]+[(64,2)]+[(64,1)]*5+[(128,2),(128,1)]):
            cin=g.tensors[x]['c'];x=g.conv(x,cin,3,s,1,groups=cin,label=f'dw{i+1}')
            x=g.conv(x,out,label=f'pw{i+1}')
        x=g.unary(2,x,label='global_average');g.conv(x,10,relu=False,label='classifier')
    else: raise ValueError(name)
    return g

def write_graph(g):
    out=ROOT/'test_program/src';m=g.manifest();end=g.tensors[-1];arena=(end['offset']+end['h']*end['w']*end['c']+63)//64*64
    maxk=max(o['kp'] for o in g.ops);lines=['// 自动生成的缩减网络；未使用训练权重。',f'#define NET_NAME "{g.name}"',f'#define NET_OPS {len(g.ops)}u',f'#define NET_TENSORS {len(g.tensors)}u',f'#define NET_ARENA_BYTES {arena}u',f'#define NET_MAX_K {maxk}u']
    for i,(w,b) in enumerate(zip(g.weights,g.biases)):
        lines.append(f'static const signed char weights_{i}[] __attribute__((section(".model_weights"),aligned(64))) = {{')
        lines.extend(','.join(map(str,w[j:j+64]))+',' for j in range(0,len(w),64));lines.append('};')
        lines.append(f'static const int biases_{i}[] = {{'+','.join(map(str,b))+'};')
    lines.append('static const tensor_t tensors[] = {')
    lines.extend('{'+','.join(str(t[x]) for x in ['h','w','c','offset'])+'},' for t in g.tensors);lines.append('};')
    lines.append('static const operation_t operations[] = {')
    for o in g.ops:
        vals=[str(o[x]) for x in ['kind','src','other','dst','k','stride','pad','groups','relu','shift','kp']]
        wid=o['wid'];vals += [f'weights_{wid}' if wid>=0 else '0',f'biases_{wid}' if wid>=0 else '0']
        lines.append('{'+','.join(vals)+'}, // '+o['label'])
    lines.append('};')
    (out/(g.name+'_model.h')).write_text('\n'.join(lines)+'\n')
    (out/(g.name+'.c')).write_text('// 缩减网络，完整拓扑和尺寸见生成器及评估文档。\n#define NETWORK_MODEL_HEADER "'+g.name+'_model.h"\n#include "network_bench.h"\n')
    target=ROOT/'build/network_exploration/models';target.mkdir(parents=True,exist_ok=True);(target/(g.name+'.json')).write_text(json.dumps(m,separators=(',',':')))
    print(g.name,'MACs',m['macs'],'weights',m['logical_weights'],'packed',m['packed_weight_bytes'],'arena',arena)

if __name__=='__main__':
    for name in ['resnet50_small','alexnet_small','mobilenet_small']:write_graph(make_graph(name))
