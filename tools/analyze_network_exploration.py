#!/usr/bin/env python3
"""汇总已验证捕获、分层周期和被动活动；未通过的运行不进入性能表。"""
from pathlib import Path
import json,re,struct,hashlib
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'build/network_exploration'

def standard_models():
    results={}
    def start(name,size,cin):return dict(name=name,h=size,w=size,c=cin,macs=0,weights=0,peak_activation=size*size*cin,max_k=0,conv_or_fc=0)
    def conv(s,cout,k=1,stride=1,pad=0,groups=1):
        h=(s['h']+2*pad-k)//stride+1;w=(s['w']+2*pad-k)//stride+1;inner=k*k*(s['c']//groups)
        s['macs']+=h*w*cout*inner;s['weights']+=cout*inner;s['max_k']=max(s['max_k'],inner);s['conv_or_fc']+=1
        s.update(h=h,w=w,c=cout);s['peak_activation']=max(s['peak_activation'],h*w*cout)
    def pool(s,pad=0):s.update(h=(s['h']+2*pad-3)//2+1,w=(s['w']+2*pad-3)//2+1)
    s=start('ResNet-50 V1.5',224,3);conv(s,64,7,2,3);pool(s,1)
    for stage,(plane,count) in enumerate(zip([64,128,256,512],[3,4,6,3])):
        for b in range(count):
            h,w,cin=s['h'],s['w'],s['c'];stride=2 if stage and b==0 else 1
            conv(s,plane);conv(s,plane,3,stride,1);conv(s,plane*4)
            if cin!=plane*4 or stride!=1:
                inner=cin;oh=(h-1)//stride+1;ow=(w-1)//stride+1
                s['weights']+=inner*plane*4;s['macs']+=oh*ow*inner*plane*4;s['max_k']=max(s['max_k'],inner);s['conv_or_fc']+=1
    s.update(h=1,w=1);conv(s,1000);results['resnet50']=s
    s=start('AlexNet torchvision',224,3);conv(s,64,11,4,2);pool(s);conv(s,192,5,1,2);pool(s)
    conv(s,384,3,1,1);conv(s,256,3,1,1);conv(s,256,3,1,1);pool(s)
    s.update(h=1,w=1,c=256*6*6);conv(s,4096);conv(s,4096);conv(s,1000);results['alexnet']=s
    s=start('MobileNet V1 1.0',224,3);conv(s,32,3,2,1)
    for cout,stride in [(64,1),(128,2),(128,1),(256,2),(256,1),(512,2)]+[(512,1)]*5+[(1024,2),(1024,1)]:
        conv(s,s['c'],3,stride,1,s['c']);conv(s,cout)
    s.update(h=1,w=1);conv(s,1000);results['mobilenet_v1']=s
    for s in results.values():
        s['ideal_npu_compute_cycles_at_64_mac']= (s['macs']+63)//64
        s['ideal_compute_ms_at_200mhz']=s['ideal_npu_compute_cycles_at_64_mac']/200000
        s['max_one_8_channel_weight_tile_bytes']=((s['max_k']+7)//8)*8*8
    return results

def summarize():
    results={}
    for variant in ['b2','b32','b32_profile','b32_os','b32_ws','b32_dw_cpu','b32_fast_pack','b32_fast_pack_profile','b32_fast_pack_dw_cpu','b2_scalar','b32_scalar','b32_profile_scalar','b32_policy_b2']:
      for program in ['lenet5','resnet50_small','alexnet_small','mobilenet_small']:
        base=OUT/variant/program
        if not base.exists():continue
        captures=sorted(p for p in base.iterdir() if p.is_dir() and (p/'result.json').exists())
        good=[p for p in captures if json.loads((p/'result.json').read_text())['exit_code']==0 and (p/'validation.json').exists() and json.loads((p/'validation.json').read_text())['passed']]
        if not good:continue
        p=good[-1];log=(p/'simulation.log').read_text()
        cpu=int(re.search(r'CPU inference cycles:\s*(\d+)',log)[1]);npu=int(re.search(r'NPU inference cycles:\s*(\d+)',log)[1])
        entry=dict(capture=str(p.relative_to(ROOT)),cpu_cycles=cpu,npu_cycles=npu,speedup=cpu/npu,validation=True,
                   firmware_sha256=hashlib.sha256((p/'firmware.elf').read_bytes()).hexdigest())
        if program!='lenet5':
            model=json.loads((OUT/'models'/f'{program}.json').read_text());entry.update(macs=model['macs'],packed_weights=model['packed_weight_bytes'],logical_weights=model['logical_weights'])
            entry['effective_gops_200mhz']=2*model['macs']/npu*.2
            entry['useful_mac_utilization']=model['macs']/(64*npu)
            layers=[]
            for match in re.finditer(r'LAYER\s*(\d+)\s+(\d+)\s+(\d+)((?:\s+\d+){6})',log):
                i,c,n=int(match[1]),int(match[2]),int(match[3]);o=model['ops'][i]
                layers.append(dict(index=i,label=o['label'],kind=o['kind'],groups=o['groups'],cpu_cycles=c,npu_cycles=n,macs=o['macs'],parts=list(map(int,match[4].split()))))
            entry['layers']=layers
        else:entry['macs']=281640;entry['effective_gops_200mhz']=2*281640/npu*.2
        cmd=json.loads((p/'result.json').read_text())['command']
        pp=[x.split('=',1)[1] for x in cmd if x.startswith('+ppa_stats=')]
        if (p/'hardware.json').exists():entry['hardware']=json.loads((p/'hardware.json').read_text())
        elif pp and Path(pp[0]).exists():entry['hardware']=json.loads(Path(pp[0]).read_text())
        # 逐周期PE掩码统计。MAC事件只发生于NPU执行期间；CPU整网不驱动阵列。
        cache=p/'activity_summary.json'
        if cache.exists():
            activity=json.loads(cache.read_text())
        else:
            mac=busy=dma=array_dma=0
            with (p/'cycles.bin').open('rb') as f:
                while block:=f.read(16*65536):
                    for mask,pc,flags in struct.iter_unpack('<QII',block):
                        mac+=mask.bit_count();busy+=bool(mask);dma+=flags&1;array_dma+=bool(mask) and bool(flags&1)
            activity=dict(physical_mac_events=mac,mac_busy_cycles=busy,dma_busy_cycles=dma,dma_mac_overlap_cycles=array_dma)
            cache.write_text(json.dumps(activity,indent=2)+'\n')
        entry.update(activity)
        entry['physical_pe_utilization']=activity['physical_mac_events']/(64*npu)
        entry['busy_pe_utilization']=activity['physical_mac_events']/(64*activity['mac_busy_cycles']) if activity['mac_busy_cycles'] else 0
        if program!='lenet5':
            for label in ['DMA transfers','DMA input bytes','DMA output bytes','NPU tasks']:
                m=re.search(re.escape(label)+r':\s*(\d+)',log)
                if m:entry[label.lower().replace(' ','_')]=int(m[1])
        results[f'{program}/{variant}']=entry
        print(program,variant,cpu,npu,round(cpu/npu,3),'physical_util',round(entry['physical_pe_utilization']*100,2),flush=True)
    (OUT/'summary.json').write_text(json.dumps(dict(runs=results,standard_models=standard_models()),indent=2)+'\n')
    return results

if __name__=='__main__':summarize()
