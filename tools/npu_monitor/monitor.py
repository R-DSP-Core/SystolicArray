#!/usr/bin/env python3
"""Build/run the optional Verilator observer and serve its live JSONL trace.
Python standard library only; bind to localhost by default. Ctrl-C stops only
this command's simulator. --replay reads an existing trace without running RTL.
"""
import argparse
from collections import deque
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import shutil
import struct
import sys
from pathlib import Path
import subprocess
import threading
import time
from urllib.parse import parse_qs, urlsplit

from code_map import CodeMap

ROOT = Path(__file__).resolve().parents[2]
ASSETS = Path(__file__).resolve().parent


class ActivityIndex:
    """Incremental exact busy ranges and utilization, independent of UI history."""
    RECORD = struct.Struct('<QII')

    def __init__(self, path):
        self.path = path
        self.indexed = 0
        self.busy_cycles = 0
        self.macs = 0
        self.ranges = []
        self.lock = threading.Lock()
        self.stop = threading.Event()

    def update(self, limit=262144):
        if not self.path.is_file():
            return 0
        with self.lock:
            available = self.path.stat().st_size // self.RECORD.size - self.indexed
            count = min(limit, available)
            if count <= 0:
                return 0
            with self.path.open('rb') as stream:
                stream.seek(self.indexed * self.RECORD.size)
                chunk = stream.read(count * self.RECORD.size)
            for mask, pc, flags in self.RECORD.iter_unpack(chunk):
                self.indexed += 1
                if not mask:
                    continue
                self.busy_cycles += 1
                self.macs += mask.bit_count()
                if self.ranges and self.ranges[-1][1] == self.indexed - 1:
                    self.ranges[-1][1] = self.indexed
                else:
                    self.ranges.append([self.indexed, self.indexed])
        return count

    def follow(self):
        while not self.stop.is_set():
            if not self.update():
                self.stop.wait(0.1)

    def snapshot(self):
        with self.lock:
            return dict(indexed_cycles=self.indexed, busy_cycles=self.busy_cycles,
                        macs=self.macs, utilization=self.macs / (64 * self.busy_cycles)
                        if self.busy_cycles else None, ranges=[r[:] for r in self.ranges])


class CycleTrace:
    """Constant-size records allow seeking any captured cycle without a huge RAM cache."""
    RECORD = struct.Struct('<IIII')

    def __init__(self, path):
        self.path = path

    @property
    def count(self):
        return self.path.stat().st_size // self.RECORD.size if self.path.is_file() else 0

    def read(self, cycle):
        if not 1 <= cycle <= self.count:
            raise ValueError('Cycle is outside the captured range')
        with self.path.open('rb') as stream:
            stream.seek((cycle - 1) * self.RECORD.size)
            lo, hi, pc, flags = self.RECORD.unpack(stream.read(self.RECORD.size))
        mask = lo | (hi << 32)
        return dict(cycle=cycle, pe=[(mask >> p) & 1 for p in range(64)],
            dma=bool(flags & 1), controller=bool(flags & 2), acc=bool(flags & 4),
            array=bool(flags & 8), ws=bool(flags & 16), retired=bool(flags & 32),
            wb_valid=bool(flags & 64), state=(flags >> 8) & 7, pc=pc)

    def next_active(self, cycle):
        # Skip CPU-only initialization/reference periods without recording JSON
        # for every idle cycle. The binary remains the exact source of truth.
        total = self.count
        with self.path.open('rb') as stream:
            stream.seek(max(0, cycle) * self.RECORD.size)
            current = max(0, cycle) + 1
            while current <= total:
                count = min(65536, total-current+1)
                chunk = stream.read(count * self.RECORD.size)
                for lo, hi, pc, flags in self.RECORD.iter_unpack(chunk):
                    if lo or hi:
                        return current
                    current += 1
        return None


class TraceStore:
    def __init__(self, path, capacity=20000):
        self.path = path
        self.samples = deque(maxlen=capacity)
        self.meta = None
        self.ended = False
        self.error = None
        self.sequence = 0
        self.lock = threading.Lock()
        self.stop = threading.Event()

    def ingest(self, line):
        try:
            record = json.loads(line)
            with self.lock:
                if record['type'] == 'meta':
                    self.meta = record
                elif record['type'] == 'sample':
                    self.sequence += 1
                    record['seq'] = self.sequence
                    self.samples.append(record)
                elif record['type'] == 'end':
                    self.ended = True
        except (ValueError, KeyError, TypeError) as error:
            with self.lock:
                self.error = 'Invalid trace record: ' + str(error)

    def follow(self):
        # A partial final line is held until the writer flushes its newline.
        pending = b''
        with self.path.open('rb') as stream:
            while not self.stop.is_set():
                chunk = stream.read(256 * 1024)
                if not chunk:
                    self.stop.wait(0.05)
                    continue
                pending += chunk
                lines = pending.split(b'\n')
                pending = lines.pop()
                for line in lines:
                    if line.strip():
                        self.ingest(line)

    def snapshot(self, after=0, limit=512):
        with self.lock:
            records = [s for s in self.samples if s['seq'] > after][:limit]
            return dict(meta=self.meta, samples=records, ended=self.ended,
                        capacity=self.samples.maxlen,
                        error=self.error, latest=self.sequence,
                        first=self.samples[0]['seq'] if self.samples else 0)

    def sample_at(self, cycle):
        """Select the latest completed window, without replaying client batches."""
        with self.lock:
            for sample in reversed(self.samples):
                if sample['cycle'] <= cycle:
                    return sample
        return None


def handler_for(store, process, log_path, cycles=None, code=None, activity=None):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            request = urlsplit(self.path)
            if request.path == '/api/cycle':
                try:
                    query = parse_qs(request.query)
                    cycle = int(query.get('cycle', ['1'])[0])
                    if not cycles or not cycles.count:
                        raise ValueError('No per-cycle capture. Re-run with the new observer.')
                    if query.get('next_active') == ['1']:
                        found = cycles.next_active(cycle)
                        if found is None:
                            raise ValueError('No later MAC activity in the captured range')
                        cycle = found
                    data = cycles.read(cycle)
                    data['spm_snapshot'] = store.sample_at(cycle)
                    data['code'] = code.lookup(data['pc']) if code and data['wb_valid'] else None
                    body = json.dumps(data, ensure_ascii=False).encode()
                    content_type = 'application/json; charset=utf-8'
                except ValueError as error:
                    self.send_error(400, str(error))
                    return
            elif request.path == '/api':
                try:
                    after = max(0, int(parse_qs(request.query).get('after', ['0'])[0]))
                except ValueError:
                    self.send_error(400, 'after must be an integer')
                    return
                data = store.snapshot(after)
                data['cycle_count'] = cycles.count if cycles else 0
                data['activity'] = activity.snapshot() if activity else None
                data['exit_code'] = process.poll() if process else None
                data['replay'] = process is None
                data['log'] = str(log_path) if log_path else None
                body = json.dumps(data, separators=(',', ':')).encode()
                content_type = 'application/json; charset=utf-8'
            elif request.path == '/app.js':
                body = (ASSETS / 'app.js').read_bytes()
                content_type = 'text/javascript; charset=utf-8'
            elif request.path in ('/', '/index.html'):
                body = (ASSETS / 'index.html').read_bytes()
                content_type = 'text/html; charset=utf-8'
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass
    return Handler


def positive(text):
    value = int(text)
    if value <= 0:
        raise argparse.ArgumentTypeError('must be positive')
    return value


def run_command(command, log_path):
    print('Building; log:', log_path, flush=True)
    with log_path.open('w') as log:
        result = subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
    if result.returncode:
        tail = log_path.read_text(errors='replace').splitlines()[-25:]
        raise RuntimeError('Build failed; RTL was not modified.\n' + '\n'.join(tail))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--program', choices=['npu_v5', 'lenet5', 'npu_full', 'hello'], default='lenet5')
    parser.add_argument('--firmware', type=Path, help='Use an existing HEX instead of building C')
    parser.add_argument('--elf', type=Path, help='Matching ELF for custom firmware or old replay')
    parser.add_argument('--replay', type=Path, help='View an existing JSONL trace, no simulation')
    parser.add_argument('--interval', type=positive, default=1000, help='Cycles per exact aggregate window')
    parser.add_argument('--timeout', type=positive, default=50000000)
    parser.add_argument('--history', type=positive, default=20000, help='Samples retained in server/browser')
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--no-build', action='store_true', help='Reuse the monitor-enabled simulator')
    parser.add_argument('--background', action='store_true', help='Detach the server and write its console to a log')
    parser.add_argument('--sim-arg', action='append', default=[], help='Extra simulator plusarg (repeatable)')
    args = parser.parse_args()
    base = ROOT / 'build/npu_monitor'
    base.mkdir(parents=True, exist_ok=True)
    if args.background:
        console_path = base / ('server_' + datetime.now().strftime('%Y%m%d_%H%M%S_%f') + '.log')
        with console_path.open('w') as console:
            child = subprocess.Popen([sys.executable, str(Path(__file__).resolve()),
                *[arg for arg in sys.argv[1:] if arg != '--background']],
                cwd=ROOT, stdin=subprocess.DEVNULL, stdout=console,
                stderr=subprocess.STDOUT, start_new_session=True)
        print(f'Background server PID: {child.pid}', flush=True)
        print(f'Server console: {console_path}', flush=True)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            output = console_path.read_text(errors='replace')
            if child.poll() is not None:
                parser.exit(1, 'Server failed to start:\n' + output)
            if 'Open http://' in output:
                print(output, end='', flush=True)
                return
            time.sleep(0.1)
        print('Server is still starting; see the console log for its address.', flush=True)
        return
    process = None
    log_stream = None
    store = None
    server = None
    log_path = None
    code = CodeMap()
    activity = None
    try:
        # Reserve the port before starting expensive builds or a simulator.
        server = ThreadingHTTPServer((args.host, args.port), BaseHTTPRequestHandler)
        if args.replay:
            trace_path = args.replay.resolve()
            if not trace_path.is_file():
                raise RuntimeError('Trace not found: ' + str(trace_path))
            code = CodeMap.from_elf(args.elf.resolve()) if args.elf else CodeMap.load(trace_path.parent / 'code.json')
        else:
            obj = base / 'obj'
            binary = obj / 'Vcv32e40x_verilator_top'
            if not args.no_build:
                run_command(['make', '-C', 'tb/verilator', 'build', 'LIVE_MONITOR=1',
                             'BUILD_DIR=' + str(obj)], base / 'build.log')
            if not binary.is_file():
                raise RuntimeError('Monitor simulator missing. Run without --no-build.')
            firmware_dir = base / 'firmware' / args.program
            firmware = args.firmware.resolve() if args.firmware else firmware_dir / 'bin' / (args.program + '.hex')
            elf = args.elf.resolve() if args.elf else (None if args.firmware else firmware_dir / (args.program + '.elf'))
            if not args.firmware:
                run_command(['make', '-C', 'test_program', 'PROGRAM=' + args.program,
                    'WORK_DIR=' + str(firmware_dir), 'BIN_DIR=' + str(firmware_dir / 'bin'), 'all'], base / 'firmware.log')
            if not firmware.is_file():
                raise RuntimeError('Firmware not found: ' + str(firmware))
            run_dir = base / datetime.now().strftime('%Y%m%d_%H%M%S_%f')
            run_dir.mkdir()
            trace_path = run_dir / 'trace.jsonl'
            trace_path.touch()
            shutil.copy2(firmware, run_dir / 'firmware.hex')
            if elf:
                if not elf.is_file():
                    raise RuntimeError('ELF not found: ' + str(elf))
                code = CodeMap.from_elf(elf)
                code.check_hex(firmware)
                code.save(run_dir / 'code.json')
                shutil.copy2(elf, run_dir / 'firmware.elf')
            log_path = run_dir / 'simulation.log'
            log_stream = log_path.open('w')
            reserved = ('+npu_monitor=', '+npu_monitor_interval=', '+npu_monitor_cycles=', '+firmware=', '+timeout_cycles=')
            if any(a.startswith(reserved) for a in args.sim_arg):
                raise RuntimeError('Use dedicated options for monitor, firmware and timeout.')
            process = subprocess.Popen([str(binary), '+firmware=' + str(run_dir / 'firmware.hex'),
                '+timeout_cycles=' + str(args.timeout), '+npu_monitor=' + str(trace_path),
                '+npu_monitor_interval=' + str(args.interval),
                '+npu_monitor_cycles=' + str(run_dir / 'cycles.bin'), *args.sim_arg],
                cwd=ROOT, stdout=log_stream, stderr=subprocess.STDOUT)
        store = TraceStore(trace_path, args.history)
        cycle_path = trace_path.parent / 'cycles.bin'
        activity = ActivityIndex(cycle_path)
        threading.Thread(target=activity.follow, daemon=True).start()
        server.RequestHandlerClass = handler_for(store, process, log_path,
            CycleTrace(cycle_path), code, activity)
        thread = threading.Thread(target=store.follow, daemon=True)
        thread.start()
        address, port = server.server_address
        print(f'Open http://{args.host}:{port} in your browser', flush=True)
        print(f'For SSH/VS Code remote sessions: forward server port {port} first. '
              '127.0.0.1 is local to each computer.', flush=True)
        print('Trace:', trace_path, flush=True)
        if log_path:
            print('Simulator log:', log_path, flush=True)
        print('Ctrl-C stops the server and its simulator. The trace remains for replay.', flush=True)
        server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        print('\nStopped.')
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        parser.exit(1, str(error) + '\n')
    finally:
        if store:
            store.stop.set()
        if activity:
            activity.stop.set()
        if server:
            server.server_close()
        if process and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if log_stream:
            log_stream.close()


if __name__ == '__main__':
    main()
