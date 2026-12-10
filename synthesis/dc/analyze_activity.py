#!/usr/bin/env python3
"""Summarize the passive 16-byte/cycle observer without changing firmware timing."""
import argparse
from collections import Counter
import json
from pathlib import Path
import struct


def summarize(capture):
    perf = json.loads((capture / 'performance.json').read_text())
    code = json.loads((capture / 'code.json').read_text())
    custom = {}
    for ins in code['instructions']:
        raw = bytes.fromhex(ins['raw'])
        if len(raw) == 4:
            word = int.from_bytes(raw, 'little')
            if word & 0x7f == 0x0b:
                custom[ins['pc']] = (word >> 25) & 0x7f
    counts = Counter()
    per_pe = [0] * 64
    histogram = Counter()
    previous = 0
    first = last = None
    for cycle, (mask, pc, flags) in enumerate(struct.iter_unpack('<QII', (capture / 'cycles.bin').read_bytes()), 1):
        counts['trace_cycles'] += 1
        for bit, name in enumerate(['dma', 'scheduler', 'acc', 'array_en']):
            counts[name + '_cycles'] += bool(flags & (1 << bit))
            counts[name + '_bursts'] += bool((flags & (1 << bit)) and not (previous & (1 << bit)))
        active = mask.bit_count()
        if mask:
            first = first or cycle
            last = cycle
            counts['mac_busy_cycles'] += 1
            counts['macs'] += active
            histogram[active] += 1
            counts['mac_and_dma_cycles'] += bool(flags & 1)
            for pe in range(64):
                per_pe[pe] += (mask >> pe) & 1
        counts['scheduler_and_dma_cycles'] += (flags & 3) == 3
        counts['dma_only_cycles'] += bool(flags & 1) and not (flags & 2)
        counts['scheduler_only_cycles'] += bool(flags & 2) and not (flags & 1)
        if flags & 32 and pc in custom:
            counts['instructions_' + str(custom[pc])] += 1
        previous = flags
    spm_reads, spm_writes = [0]*3, [0]*3
    final_coverage = [0]*3
    for line in (capture / 'trace.jsonl').read_text().splitlines():
        sample = json.loads(line)
        if sample['type'] != 'sample':
            continue
        for i, spm in enumerate(sample['spm']):
            spm_reads[i] += sum(spm['read'])
            spm_writes[i] += sum(spm['write'])
            final_coverage[i] = sum(spm['used'])
    npu = perf['npu_cycles']
    return dict(capture=str(capture.resolve()), performance=perf, counts=dict(counts),
                first_mac_cycle=first, last_mac_cycle=last,
                pe_mac_counts=per_pe, active_pe_histogram=dict(sorted(histogram.items())),
                spm_read_elements=spm_reads, spm_write_elements=spm_writes,
                spm_unique_written_elements=final_coverage,
                busy_utilization=counts['macs']/(64*counts['mac_busy_cycles']),
                inference_utilization=counts['macs']/(64*npu),
                effective_ops_per_cycle=2*counts['macs']/npu,
                mac_duty_cycle=counts['mac_busy_cycles']/npu,
                dma_scheduler_overlap_fraction=counts['scheduler_and_dma_cycles']/max(counts['scheduler_cycles'],1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    capture = args.capture
    if not (capture / 'cycles.bin').exists():
        candidates = sorted(p.parent for p in capture.glob('*/performance.json'))
        if not candidates:
            parser.error('No completed capture found')
        capture = candidates[-1]
    result = summarize(capture)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({k:v for k,v in result.items() if k not in ['pe_mac_counts','active_pe_histogram']}, indent=2))

if __name__ == '__main__':
    main()
