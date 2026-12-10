#!/usr/bin/env python3
"""Generate local TSMC 1R1W macros from the installed PDK; no PDK data is shipped."""
import os
import argparse
from pathlib import Path
import re
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[2]
PDK = Path('/opt/eda/pdk/TSMC28/Memory')
OUT = ROOT/'build/sram_evaluation/compiler'


def main():
    global OUT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=OUT)
    parser.add_argument('--configs', nargs='+', default=['256x8m4s', '256x32m4s'])
    args = parser.parse_args()
    OUT = args.output.resolve()
    configs = args.configs
    if any(not re.fullmatch(r'\d+x\d+m\d+[sf]', config) for config in configs):
        parser.error('Macro configuration must have the form 256x8m4s')
    OUT.mkdir(parents=True, exist_ok=True)
    family = 'tsn28hpcp2prf_20120200_130a'
    archive = next((PDK/family).rglob(family+'.tar.gz'))
    # The PDK distribution has a nested archive. Extract only compiler inputs
    # by basename into the evaluation directory, never into the installed PDK.
    wanted = {family+'.mco', 'tsn28hpcp2prf_130a.pl'}
    if any(not (OUT/name).exists() for name in wanted):
        with tarfile.open(archive) as outer:
            inner_member = next(m for m in outer.getmembers() if m.isfile() and m.name.endswith('.tar.gz'))
            with tarfile.open(fileobj=outer.extractfile(inner_member), mode='r:gz') as inner:
                for m in inner.getmembers():
                    if m.isfile() and Path(m.name).name in wanted:
                        with (OUT/Path(m.name).name).open('wb') as stream:
                            import shutil
                            shutil.copyfileobj(inner.extractfile(m), stream)
    mc = next((PDK/'1').rglob('MC2_2012.02.00.d/bin/Linux-64/mc2-eu'))
    env = os.environ.copy()
    env.update(MC2_INSTALL_DIR=str(mc.parents[2]), MC_HOME=str(OUT))
    env['PATH'] = str(mc.parent)+os.pathsep+env['PATH']
    (OUT/'npu_config.txt').write_text('\n'.join(configs)+'\n')
    command = ['perl', 'tsn28hpcp2prf_130a.pl', '-file', 'npu_config.txt',
               '-SVT', '-NonBIST', '-NonBWEB', '-NonSLP', '-NonSD',
               '-PVT', 'tt0p9v25c', '-VERILOG', '-NLDM', '-LEF', '-DATASHEET']
    with (OUT/'prepare.log').open('w') as log:
        subprocess.run(command, cwd=OUT, env=env, stdout=log, stderr=subprocess.STDOUT,
                       check=True, timeout=120)
    script = []
    for config in configs:
        f = next(OUT.glob(f'*{config}_130a/NLDM/*tt0p9v25c.lib'))
        libname = re.search(r'library\s*\(\s*([^\s)]+)', f.read_text())[1]
        script += [f'read_lib {{{f}}}',
                   f'write_lib {libname} -format db -output {{{f.with_suffix(".db")}}}']
    script.append('quit')
    tcl = OUT/'compile_libs.tcl'
    tcl.write_text('\n'.join(script)+'\n')
    # Keep original macro timing tables. This LC release can crash at teardown
    # after writing databases for the old compiler's deprecated memory groups.
    lcroot = Path('/opt/eda/lc/lc/2026.03-SP1')
    with (OUT/'compile_db.log').open('w') as log:
        result = subprocess.run([str(lcroot/'linux64/lc/bin/lc_shell_exec'), '-r', str(lcroot), '-f', str(tcl)],
                                cwd=OUT, stdout=log, stderr=subprocess.STDOUT, timeout=60)
    if result.returncode:
        # Some LC releases crash during teardown after writing both .db files.
        # Keep this visible; DC must still successfully link and use the files.
        print('Library Compiler exited abnormally; inspect compile_db.log and validate .db through DC.')
    for config in configs:
        dbs = list(OUT.glob(f'*{config}_130a/NLDM/*tt0p9v25c.db'))
        if len(dbs)!=1 or dbs[0].stat().st_size==0:
            raise RuntimeError(f'Missing compiled .db for {config}')
    print('Generated SVT 1R1W SRAM: '+', '.join(configs)+'; Verilog, LEF, TT Liberty/.db.')


if __name__ == '__main__':
    main()
