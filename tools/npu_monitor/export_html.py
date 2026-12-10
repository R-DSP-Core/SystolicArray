#!/usr/bin/env python3
"""Package a finished observer capture as a standalone, offline HTML file."""
import argparse
import base64
import gzip
import json
from pathlib import Path
import tempfile
from monitor import ActivityIndex

ASSETS = Path(__file__).resolve().parent


def export_html(run_dir, output=None, exit_code=None):
    run_dir = Path(run_dir)
    output = Path(output) if output else run_dir / 'observation.html'
    meta, samples, ended, error = None, [], False, None
    with (run_dir / 'trace.jsonl').open() as stream:
        for line in stream:
            if not line.endswith('\n'):  # Crashed writers can leave an incomplete last line.
                continue
            try:
                record = json.loads(line)
                if record['type'] == 'meta':
                    meta = record
                elif record['type'] == 'sample':
                    record['seq'] = len(samples) + 1
                    samples.append(record)
                elif record['type'] == 'end':
                    ended = True
            except (ValueError, KeyError) as exc:
                error = str(exc)
    if meta is None:
        raise ValueError('Capture contains no observer metadata')
    cycles = run_dir / 'cycles.bin'
    activity = ActivityIndex(cycles)
    while activity.update():
        pass
    code_path = run_dir / 'code.json'
    code = json.loads(code_path.read_text()) if code_path.exists() else dict(instructions=[], files={})
    log = run_dir / 'simulation.log'
    payload = dict(meta=meta, samples=samples, ended=ended, error=error, code=code,
                   activity=activity.snapshot(), exit_code=exit_code,
                   output=log.read_text(errors='replace')[-16000:] if log.exists() else '')
    packed = base64.b64encode(gzip.compress(json.dumps(payload, ensure_ascii=False,
                              separators=(',', ':')).encode(), mtime=0)).decode()
    bootstrap = (ASSETS / 'offline.js').read_text()
    app = (ASSETS / 'app.js').read_text()
    scripts = '<script>\n' + bootstrap + '\ninstallOfflineCapture().then(()=>{\n' + app
    scripts += '\n}).catch(error=>{document.getElementById("status").textContent="离线数据加载失败";document.getElementById("log").textContent=String(error);});\n</script>'
    template = (ASSETS / 'index.html').read_text().replace('<script src="/app.js"></script>', 'OFFLINE_CAPTURE_MARKER')
    before, after = template.split('OFFLINE_CAPTURE_MARKER')
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_suffix(output.suffix + '.tmp')
    try:
        with tempfile.TemporaryFile() as compressed:
            with gzip.GzipFile(fileobj=compressed, mode='wb', mtime=0) as encoder:
                with cycles.open('rb') as source:
                    remaining = cycles.stat().st_size // 16 * 16
                    while remaining:
                        chunk = source.read(min(1024*1024, remaining))
                        encoder.write(chunk)
                        remaining -= len(chunk)
            compressed.seek(0)
            with temporary.open('w') as target:
                target.write(before)
                target.write('<script type="application/octet-stream" id="capture-json">'+packed+'</script>')
                target.write('<script type="application/octet-stream" id="capture-cycles">')
                while chunk := compressed.read(65535):  # Multiple of 3: base64 chunks concatenate safely.
                    target.write(base64.b64encode(chunk).decode())
                target.write('</script>')
                target.write(scripts)
                target.write(after)
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)
    return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run_dir', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--exit-code', type=int)
    args = parser.parse_args()
    print(export_html(args.run_dir, args.output, args.exit_code))
