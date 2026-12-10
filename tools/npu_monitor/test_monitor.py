"""Meaningful stream/parser and local HTTP integration checks (stdlib only)."""
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

spec = importlib.util.spec_from_file_location('monitor', Path(__file__).with_name('monitor.py'))
monitor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(monitor)


class StreamTests(unittest.TestCase):
    def test_partial_line_is_not_published_until_complete(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'trace.jsonl'
            path.write_bytes(b'{"type":"sample","cycle":')
            store = monitor.TraceStore(path)
            thread = threading.Thread(target=store.follow)
            thread.start()
            try:
                time.sleep(0.08)
                self.assertEqual(store.snapshot()['samples'], [])
                with path.open('ab') as output:
                    output.write(b'42,"span":2}\n')
                deadline = time.monotonic() + 2
                while store.sequence == 0 and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertEqual(store.snapshot()['samples'][0]['cycle'], 42)
                self.assertIsNone(store.error)
            finally:
                store.stop.set()
                thread.join(2)

    def test_eviction_preserves_monotonic_cursor_and_reports_capacity(self):
        store = monitor.TraceStore(Path('/unused'), capacity=2)
        for cycle in range(4):
            store.ingest(json.dumps(dict(type='sample', cycle=cycle, span=1)))
        snapshot = store.snapshot(after=1)
        self.assertEqual([x['seq'] for x in snapshot['samples']], [3, 4])
        self.assertEqual(snapshot['first'], 3)
        self.assertEqual(snapshot['latest'], 4)
        self.assertEqual(snapshot['capacity'], 2)
        self.assertEqual(store.snapshot(after=4)['samples'], [])

    def test_selected_window_is_not_client_history_replay(self):
        store = monitor.TraceStore(Path('/unused'))
        for cycle in [10, 20, 30]:
            store.ingest(json.dumps(dict(type='sample', cycle=cycle, span=10)))
        self.assertIsNone(store.sample_at(9))
        self.assertEqual(store.sample_at(15)['cycle'], 10)
        self.assertEqual(store.sample_at(20)['cycle'], 20)
        self.assertEqual(store.sample_at(100)['cycle'], 30)

    def test_http_serves_dashboard_incremental_samples_and_no_arbitrary_files(self):
        store = monitor.TraceStore(Path('/unused'))
        store.ingest('{"type":"meta","dim":8}')
        store.ingest('{"type":"sample","cycle":1,"span":1}')
        store.ingest('{"type":"end","cycle":1}')
        server = ThreadingHTTPServer(('127.0.0.1', 0), monitor.handler_for(store, None, None))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = 'http://127.0.0.1:' + str(server.server_port)
        try:
            with urllib.request.urlopen(url + '/') as response:
                self.assertIn('阵列实时利用率', response.read().decode())
            with urllib.request.urlopen(url + '/api?after=0') as response:
                data = json.load(response)
                self.assertTrue(data['ended'])
                self.assertTrue(data['replay'])
                self.assertEqual(len(data['samples']), 1)
            with urllib.request.urlopen(url + '/api?after=1') as response:
                self.assertEqual(json.load(response)['samples'], [])
            with self.assertRaises(urllib.error.HTTPError) as error:
                urllib.request.urlopen(url + '/../rtl/pe.sv')
            self.assertEqual(error.exception.code, 404)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

class CycleTests(unittest.TestCase):
    def test_exact_cycle_masks_wb_flags_and_partial_record(self):
        import struct
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.bin'
            flags = 1 | 2 | 16 | 32 | 64 | (5 << 8)
            path.write_bytes(struct.pack('<IIII', 1, 0x80000000, 0x1020, flags)
                + struct.pack('<IIII', 0, 0, 0x1024, 0) + b'\x00\x00')
            cycles = monitor.CycleTrace(path)
            self.assertEqual(cycles.count, 2)
            first = cycles.read(1)
            self.assertEqual(sum(first['pe']), 2)
            self.assertEqual(first['pe'][0], 1)
            self.assertEqual(first['pe'][63], 1)
            self.assertEqual(first['pc'], 0x1020)
            self.assertTrue(first['retired'])
            self.assertTrue(first['wb_valid'])
            self.assertEqual(first['state'], 5)
            self.assertEqual(cycles.next_active(0), 1)
            self.assertIsNone(cycles.next_active(1))
            self.assertEqual(sum(cycles.read(2)['pe']), 0)
            self.assertFalse(cycles.read(2)['wb_valid'])
            with self.assertRaises(ValueError):
                cycles.read(3)


    def test_http_cycle_returns_same_cycle_pe_and_source(self):
        import struct
        from code_map import CodeMap
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.bin'
            path.write_bytes(struct.pack('<IIII', 8, 0, 16, 64 | 2))
            code = CodeMap({'instructions': [dict(pc=16, asm='npu_compute x1, x2, x3',
                function='compute', file='operator.c', line=1)],
                'files': {'operator.c': ['npu_compute(a, b);']}})
            store = monitor.TraceStore(Path('/unused'))
            activity = monitor.ActivityIndex(path); activity.update()
            server = ThreadingHTTPServer(('127.0.0.1', 0),
                monitor.handler_for(store, None, None, monitor.CycleTrace(path), code, activity))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            url = 'http://127.0.0.1:' + str(server.server_port)
            try:
                with urllib.request.urlopen(url + '/api/cycle?cycle=1') as response:
                    data = json.load(response)
                    self.assertEqual(data['cycle'], 1)
                    self.assertEqual(data['pe'][3], 1)
                    self.assertEqual(sum(data['pe']), 1)
                    self.assertEqual(data['code']['current']['pc'], data['pc'])
                    self.assertEqual(data['code']['source'][0]['text'], 'npu_compute(a, b);')
                    self.assertTrue(data['wb_valid'])
                    self.assertFalse(data['retired'])
                with urllib.request.urlopen(url + '/api/cycle?cycle=0&next_active=1') as response:
                    self.assertEqual(json.load(response)['cycle'], 1)
                with urllib.request.urlopen(url + '/api') as response:
                    data = json.load(response)
                    self.assertEqual(data['activity']['ranges'], [[1, 1]])
                    self.assertEqual(data['activity']['busy_cycles'], 1)
                    self.assertAlmostEqual(data['activity']['utilization'], 1 / 64)
                with urllib.request.urlopen(url + '/app.js') as response:
                    self.assertIn('function renderCycle', response.read().decode())
            finally:
                server.shutdown(); server.server_close(); thread.join(2)

    def test_mismatched_hex_is_rejected(self):
        from code_map import CodeMap
        code = CodeMap({'instructions': [dict(pc=0, raw='13 00 00 00')], 'files': {}})
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'firmware.hex'
            path.write_text('00000013\n')
            code.check_hex(path)
            path.write_text('0000006f\n')
            with self.assertRaises(RuntimeError):
                code.check_hex(path)

    def test_source_snapshot_survives_source_file_change(self):
        from code_map import CodeMap, annotate_custom
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'code.json'
            code = CodeMap({'instructions': [dict(pc=16, asm='npu_compute x1, x2, x3',
                function='compute', file='operator.c', line=2)],
                'files': {'operator.c': ['void f(void) {', '  npu_compute(a, b);', '}']}})
            code.save(path)
            loaded = CodeMap.load(path).lookup(16)
            self.assertEqual(loaded['source'][1]['text'], '  npu_compute(a, b);')
            self.assertEqual(loaded['current']['line'], 2)
            self.assertFalse(CodeMap.load(path).lookup(20)['available'])
            self.assertIn('npu_compute', annotate_custom([0x0b, 0x86, 0x8b, 0x05], '<unknown>'))


class FullSourceTests(unittest.TestCase):
    def test_complete_source_is_independent_of_current_line(self):
        from code_map import CodeMap
        lines = ['line ' + str(i) for i in range(1, 101)]
        code = CodeMap({'instructions': [
            dict(pc=0, file='full.c', line=1, asm='nop', function='f'),
            dict(pc=4, file='full.c', line=75, asm='ret', function='f')],
            'files': {'full.c': lines}})
        first, later = code.lookup(0), code.lookup(4)
        self.assertEqual(len(later['source']), 100)
        self.assertEqual(later['source'][0], dict(number=1, text='line 1'))
        self.assertEqual(later['source'][-1], dict(number=100, text='line 100'))
        self.assertEqual(later['current']['line'], 75)
        self.assertIs(first['source'], later['source'])


class ActivityTests(unittest.TestCase):
    def test_incremental_ranges_and_busy_only_average(self):
        import struct
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.bin'
            masks = [0, 1, 3, 0, 0, 15, 0]
            path.write_bytes(b''.join(struct.pack('<QII', m, 0, 0) for m in masks))
            index = monitor.ActivityIndex(path)
            self.assertEqual(index.update(limit=2), 2)
            self.assertEqual(index.snapshot()['ranges'], [[2, 2]])
            self.assertEqual(index.update(limit=2), 2)
            self.assertEqual(index.snapshot()['ranges'], [[2, 3]])
            while index.update():
                pass
            result = index.snapshot()
            self.assertEqual(result['ranges'], [[2, 3], [6, 6]])
            self.assertEqual(result['busy_cycles'], 3)
            self.assertEqual(result['macs'], 7)
            self.assertAlmostEqual(result['utilization'], 7 / (64 * 3))
            # An incomplete write must not produce a phantom cycle. Completing
            # it later continues the index without recounting older cycles.
            record = struct.pack('<QII', (1 << 64) - 1, 0, 0)
            with path.open('ab') as stream:
                stream.write(record[:5])
            self.assertEqual(index.update(), 0)
            with path.open('ab') as stream:
                stream.write(record[5:])
            self.assertEqual(index.update(), 1)
            self.assertEqual(index.snapshot()['ranges'], [[2, 3], [6, 6], [8, 8]])
            self.assertEqual(index.snapshot()['macs'], 71)
            # Consumers cannot mutate the index through returned ranges.
            copy = index.snapshot(); copy['ranges'][0][1] = 999
            self.assertEqual(index.snapshot()['ranges'][0], [2, 3])

    def test_no_busy_cycles_has_no_average(self):
        import struct
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.bin'
            path.write_bytes(struct.pack('<QII', 0, 0, 0))
            index = monitor.ActivityIndex(path); index.update()
            self.assertIsNone(index.snapshot()['utilization'])
            self.assertEqual(index.snapshot()['ranges'], [])


if __name__ == '__main__':
    unittest.main()
