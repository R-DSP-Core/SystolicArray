#!/usr/bin/env python3
"""分析只读DMA事件记录；区分配置跨度、总线等待和可见的软件接力窗口。"""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re


def analyze(events_path, log_path):
    events=[json.loads(line) for line in events_path.read_text().splitlines()]
    log=log_path.read_text()
    if '[TENSOR VALIDATION] PASS' not in log:
        raise ValueError('需要完整且通过张量校验的LeNet运行')
    cycles=int(re.search(r'NPU inference cycles: (\d+)',log)[1])
    responses={e['request_cycle']:e for e in events if e['type']=='mmio_response'}
    starts=[e for e in events if e['type']=='dma_start']
    dones=[e for e in events if e['type']=='dma_done']
    assert len(starts)==len(dones)
    requests=[e for e in events if e['type']=='mmio_request']
    assert len(requests)==len(responses)
    assert not any(e['error'] for e in responses.values())
    states=[(0,0)]+[(e['cycle'],e['mask']) for e in events if e['type']=='engines']
    end=max(e.get('cycle',0) for e in events)+1
    intervals=[(a,b,mask) for (a,mask),(b,_) in zip(states,states[1:]+[(end,0)])]
    def span(start,end,which):
        return sum(max(0,min(end,b)-max(start,a)) for a,b,mask in intervals if which(mask))
    transfers=[]
    for index,(start,done) in enumerate(zip(starts,dones)):
        begin=starts[index-1]['cycle'] if index else 0
        writes=[r for r in requests if r['write'] and begin<r['cycle']<start['cycle']]
        assert writes and writes[-1]['address']&31==20
        ack=responses[writes[-1]['cycle']]['cycle']
        next_start=starts[index+1]['cycle'] if index+1<len(starts) else end
        polls=[r for r in requests if not r['write'] and start['cycle']<r['cycle']<next_start]
        observed=[responses[r['cycle']] for r in polls if responses[r['cycle']]['data']==2]
        assert len(observed)==1
        first_poll=polls[0]['cycle']; poll_end=observed[0]['cycle']
        config_start=writes[0]['cycle']
        t=dict(index=index,**{k:v for k,v in start.items() if k!='type'},done=done['cycle'],
               config_start=config_start,config_ack=ack,config_cycles=ack-config_start,
               config_to_launch=start['cycle']-config_start,
               config_execution_overlap=span(config_start,ack,lambda mask:bool(mask&3)),
               config_writes=len(writes),busy_cycles=span(start['cycle'],done['cycle']+1,lambda mask:bool(mask&4)),
               polls=len(polls),first_poll=first_poll,poll_end=poll_end,
               poll_span=poll_end-first_poll,
               poll_while_dma_busy=max(0,min(done['cycle'],poll_end)-first_poll),
               completion_detection_tail=max(0,poll_end-max(done['cycle'],first_poll)))
        transfers.append(t)
    totals=next(e for e in events if e['type']=='totals')
    assert sum(t['busy_cycles'] for t in transfers)==totals['dma_busy']
    sums={key:sum(t[key] for t in transfers) for key in [
        'config_cycles','config_to_launch','config_execution_overlap','config_writes','busy_cycles',
        'polls','poll_span','poll_while_dma_busy','completion_detection_tail']}
    groups=defaultdict(list)
    for t in transfers:groups[t['bytes']].append(t)
    sizes={size:dict(count=len(ts),config_mean=sum(t['config_cycles'] for t in ts)/len(ts),
         busy_mean=sum(t['busy_cycles'] for t in ts)/len(ts),polls=sum(t['polls'] for t in ts))
         for size,ts in sorted(groups.items())}
    commands=[e for e in events if e['type']=='command' and e['opcode']==2]
    tasks=[e for e in events if e['type']=='task_start']
    output_dones={e['seq']:e['cycle'] for e in events if e['type']=='task_output_done'}
    assert len(tasks)==len(commands)
    if len(tasks)!=86 or any(t['m']<=1 or t['k']>8 for t in tasks[:58]):
        raise ValueError('WS接力统计仅适用于当前86任务、前58项为WS的默认混合LeNet')
    handoffs=[]
    for i,(task,command) in enumerate(zip(tasks,commands)):
        assert task['seq']==i
        # 当前LeNet前58项为WS卷积，后续FC为OS；这里使用已检查的固定工作负载。
        if i>=58:continue
        ranges=[(0x50000000+task['a'],task['m']*8),
                (0x50010000+task['b'],task['k']*8),
                (0x50020000+task['c']*32,task['m']*32)]
        deps=[]
        for address,length in ranges:
            writes=[t for t in transfers if t['direction']==0 and t['done']<=task['cycle'] and
                    max(address,t['destination'])<min(address+length,t['destination']+t['bytes'])]
            if not writes:raise ValueError('Cannot locate input initialization')
            deps.append(max(t['done'] for t in writes))
        available=max(deps+[output_dones.get(i-1,0)+1])
        idle=span(available,command['cycle'],lambda mask:not(mask&3)) if command['cycle']>available else 0
        handoffs.append(dict(seq=i,inputs_ready=max(deps),previous_output_done=output_dones.get(i-1,0),
             submit=command['cycle'],start=task['cycle'],idle_before_submit=idle))
    ws_idle=sum(t['idle_before_submit'] for t in handoffs)
    return dict(events=str(events_path.resolve()),log=str(log_path.resolve()),npu_cycles=cycles,
        transfer_count=len(transfers),totals=totals,sums=sums,sizes=sizes,
        config_percent=100*sums['config_cycles']/cycles,
        control_bus_write_pending_percent=100*totals['write_pending']/cycles,
        extra_overlap_bound_cycles=min(totals['dma_busy'],totals['execution_busy'])-totals['overlap'],
        ws_idle_before_submit_cycles=ws_idle,ws_handoffs=handoffs,transfers=transfers,
        notes=['配置周期为首个配置写获准至START写响应，含CPU指令间隙和fence，不含此前参数准备',
               '总线pending周期与配置跨度、轮询跨度重叠，不能相加',
               '额外重叠界只针对保持现有DMA/执行片段耗时不变的时间重排，不是完整架构收益预测',
               'WS接力窗口仅适用于当前前58项WS的默认LeNet：输入已初始化且scheduler/ACC空闲而尚未SUBMIT'])


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('events',type=Path);parser.add_argument('--log',required=True,type=Path)
    parser.add_argument('--output',required=True,type=Path)
    args=parser.parse_args();result=analyze(args.events,args.log)
    args.output.parent.mkdir(parents=True,exist_ok=True)
    args.output.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({k:v for k,v in result.items() if k not in ['transfers','ws_handoffs','notes']},ensure_ascii=False,indent=2))

if __name__=='__main__':main()
