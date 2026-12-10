#!/usr/bin/env python3
"""Run firmware, retain the exact inputs and capture, then export offline HTML."""
import argparse
from datetime import datetime
import json
import re
from pathlib import Path
import shutil
import subprocess
import sys
from code_map import CodeMap
from export_html import export_html


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--simulator', required=True, type=Path)
    parser.add_argument('--firmware', type=Path)
    parser.add_argument('--elf', type=Path)
    parser.add_argument('--program', required=True)
    parser.add_argument('--output-root', required=True, type=Path)
    parser.add_argument('--interval', type=int, default=1000)
    parser.add_argument('sim_args', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.interval <= 0:
        parser.error('interval must be positive')
    extra = args.sim_args[1:] if args.sim_args[:1] == ['--'] else args.sim_args
    if any(arg.startswith(('+firmware=', '+npu_monitor=', '+npu_monitor_cycles=', '+npu_monitor_interval=')) for arg in extra):
        parser.error('firmware and observer paths are managed by this runner')
    run_dir = args.output_root.resolve() / args.program / datetime.now().strftime('%Y%m%d_%H%M%S_%f')
    run_dir.mkdir(parents=True)
    code = CodeMap.from_elf(args.elf.resolve()) if args.elf else CodeMap()
    if args.firmware:
        code.check_hex(args.firmware)
        shutil.copy2(args.firmware, run_dir / 'firmware.hex')
    if args.elf:
        shutil.copy2(args.elf, run_dir / 'firmware.elf')
    code.save(run_dir / 'code.json')
    if args.program in ('resnet50_small','alexnet_small','mobilenet_small'):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from generate_network_bench import make_graph
        (run_dir / 'model.json').write_text(json.dumps(make_graph(args.program).manifest(),separators=(',',':'))+'\n')
    command = [str(args.simulator.resolve())]
    if args.firmware:
        command.append('+firmware=' + str(run_dir / 'firmware.hex'))
    command += ['+npu_monitor=' + str(run_dir / 'trace.jsonl'),
                '+npu_monitor_cycles=' + str(run_dir / 'cycles.bin'),
                '+npu_monitor_interval=' + str(args.interval)] + extra
    memory_dump = None
    if args.program in ('lenet5','resnet50_small','alexnet_small','mobilenet_small'):
        if not args.elf:
            parser.error('LeNet validation requires its matching ELF')
        dumps = [arg.split('=', 1)[1] for arg in extra if arg.startswith('+memory_dump=')]
        memory_dump = Path(dumps[0]).resolve() if dumps else run_dir / 'memory.bin'
        if not dumps:
            command.append('+memory_dump=' + str(memory_dump))
    result = 1
    try:
        with (run_dir / 'simulation.log').open('w') as log:
            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            try:
                for line in process.stdout:
                    print(line, end='', flush=True)
                    log.write(line)
            except KeyboardInterrupt:
                process.terminate()
            result = process.wait()
    finally:
        if result == 0:
            stats = [arg.split('=',1)[1] for arg in extra if arg.startswith('+ppa_stats=')]
            if stats and Path(stats[0]).exists():
                shutil.copy2(stats[0], run_dir / 'hardware.json')
        if memory_dump is not None and result == 0:
            try:
                sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
                if args.program == 'lenet5':
                    from validate_lenet5 import validate
                    report = validate(run_dir / 'firmware.elf', memory_dump)
                else:
                    from validate_network_bench import validate
                    report = validate(run_dir / 'firmware.elf', memory_dump, args.program)
                (run_dir / 'validation.json').write_text(json.dumps(report, indent=2)+'\n')
                if not report['passed']:
                    result = 1
                message = '[TENSOR VALIDATION] ' + ('PASS' if report['passed'] else 'FAIL')
                message += f" ({len(report['tensors'])} tensors, {report['elements']} elements)"
            except Exception as error:
                result = 1
                message = '[TENSOR VALIDATION FAILED] ' + str(error)
            print(message, flush=True)
            with (run_dir / 'simulation.log').open('a') as log:
                log.write(message+'\n')
            output = (run_dir / 'simulation.log').read_text()
            cpu = re.search(r'CPU inference cycles:\s*(\d+)', output)
            npu = re.search(r'NPU inference cycles:\s*(\d+)', output)
            if cpu and npu:
                performance = dict(cpu_cycles=int(cpu[1]), npu_cycles=int(npu[1]),
                    speedup=int(cpu[1])/int(npu[1]), exit_code=result,
                    tensor_validation_passed=result == 0)
                (run_dir / 'performance.json').write_text(json.dumps(performance, indent=2)+'\n')
        (run_dir / 'result.json').write_text(json.dumps(dict(exit_code=result, command=command), indent=2)+'\n')
        try:
            html = export_html(run_dir, exit_code=result)
            latest = args.output_root.resolve() / (args.program + '.html')
            temporary = latest.with_suffix('.html.tmp')
            shutil.copyfile(html, temporary)
            temporary.replace(latest)
            print('[OBSERVATION] ' + str(latest))
            print('[CAPTURE] ' + str(run_dir))
        except Exception as error:
            print('[OBSERVATION FAILED] ' + str(error), file=sys.stderr)
            if result == 0:
                result = 1
    return result if result >= 0 else 128-result


if __name__ == '__main__':
    sys.exit(main())
