"""Item A: project on a filesystem with whole-second timestamps (R11_COARSE), HOME on the default one.
No concurrent writer: build, edit a file keeping its size, build again at once."""
import os, shutil, subprocess, sys, tempfile, time
from pathlib import Path
root = Path(__file__).resolve().parents[1]
HEADER = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    _ = Build.source!("hot")
    _ = Build.source!("dir")
    Build.finish!({})
}
'''
where = os.environ.get('R11_COARSE', str(root / 'probes'))
tmp = tempfile.mkdtemp(dir=where, prefix='run-')
home = tempfile.mkdtemp(dir=str(root / 'probes'), prefix='home-')
try:
    project = Path(tmp)
    shutil.copytree(root / 'runtime', project / 'runtime')
    (project / 'plan.roc').write_text(HEADER)
    hot = project / 'hot'; (project / 'dir').mkdir(); inner = project / 'dir/inner'
    hot.write_text('value-0'); inner.write_text('inner-0')
    def build():
        t = time.time()
        r = subprocess.run(['nice', str(root / '.six/six'), 'build'], cwd=project, env={**os.environ, 'HOME': home}, capture_output=True, text=True, timeout=300)
        return (r.stderr.strip().splitlines() or [''])[-1][:80], time.time() - t
    print('first build', build(), 'mtime of hot:', os.stat(hot).st_mtime_ns % 10**9, 'ns past the second', flush=True)
    missed = 0
    for trial in range(1, 9):
        target = hot if trial % 2 else inner
        target.write_text(('value-%d' if trial % 2 else 'inner-%d') % trial)
        last, took = build()
        stored = {f.read_text() for f in Path(home).glob('.cache/six-0.2/*/store/*/source') if f.is_file() and f.stat().st_size == 7}
        stored |= {f.read_text() for f in Path(home).glob('.cache/six-0.2/*/store/*/source/inner')}
        ok = target.read_text() in stored
        missed += not ok
        print(f'edit {trial} ({target.name}): build says {last!r} after {took:.1f}s; store holds the new bytes: {ok}', flush=True)
        time.sleep(0.13)
    print(f'{where}: edits missed {missed}/8')
finally:
    subprocess.run(['rm', '-rf', tmp, home])
