"""Verify standalone capture completeness and failed-simulation export semantics."""
import base64
import gzip
import json
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from export_html import export_html


class ExportTests(unittest.TestCase):
    def test_embedded_capture_round_trip_and_partial_record(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/'trace.jsonl').write_text('{"type":"meta","dim":8}\n{"type":"sample","cycle":1}\n{"type":')
            binary = struct.pack('<QII', 0x8000000000000001, 12, 64)
            (root/'cycles.bin').write_bytes(binary + b'partial')
            code = dict(instructions=[], files={'test.c':['</script>完整源码']})
            (root/'code.json').write_text(json.dumps(code))
            html = export_html(root, exit_code=7).read_text()
            self.assertNotIn('src="/app.js"', html)
            def unpack(name):
                match = re.search(r'id="'+name+r'">([^<]+)</script>', html)
                return gzip.decompress(base64.b64decode(match[1]))
            self.assertEqual(unpack('capture-cycles'), binary)
            data = json.loads(unpack('capture-json'))
            self.assertEqual(data['code'], code)
            self.assertEqual(data['exit_code'], 7)
            self.assertFalse(data['ended'])
            self.assertEqual(data['activity']['ranges'], [[1,1]])
            self.assertEqual(data['activity']['macs'], 2)
            self.assertEqual(data['samples'][0]['seq'], 1)

    def test_runner_keeps_failure_status_and_exports_partial_capture(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            fake=root/'simulator'
            fake.write_text('''#!/usr/bin/env python3
import sys,json,struct
from pathlib import Path
args=dict(x[1:].split('=',1) for x in sys.argv[1:])
Path(args['npu_monitor']).write_text('{"type":"meta","dim":8}\\n')
Path(args['npu_monitor_cycles']).write_bytes(struct.pack('<QII',1,0,0))
print('intentional test failure')
sys.exit(7)
''')
            fake.chmod(0o755)
            result=subprocess.run([sys.executable,str(Path(__file__).with_name('run_program.py')),
                '--simulator',str(fake),'--output-root',str(root/'out'),'--program','failure'],capture_output=True,text=True)
            self.assertEqual(result.returncode,7,result.stdout+result.stderr)
            self.assertTrue((root/'out/failure.html').is_file())
            saved=list((root/'out/failure').glob('*/result.json'))
            self.assertEqual(json.loads(saved[0].read_text())['exit_code'],7)
