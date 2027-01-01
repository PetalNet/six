"""Item A with a writer: on a whole-second filesystem, a same-size write as the build starts and
another as the driver closes the file. Before fca862e the second write kept the same times."""
import ctypes, json, os, select, shutil, subprocess, sys, tempfile, time
from pathlib import Path
root = Path(__file__).resolve().parents[1]
HEADER = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    _ = Build.source!("other")
    _ = Build.source!("KIND")
    Build.finish!({})
}
'''
libc = ctypes.CDLL('libc.so.6')
where = os.environ.get('R11_COARSE', str(root / 'probes'))
for kind in ('hot', 'dir'):
    tmp = tempfile.mkdtemp(dir=where, prefix='run-'); home = tempfile.mkdtemp(dir=str(root / 'probes'), prefix='home-')
    try:
        project = Path(tmp)
        shutil.copytree(root / 'runtime', project / 'runtime')
        (project / 'plan.roc').write_text(HEADER.replace('KIND', kind))
        (project / 'dir').mkdir()
        hot = project / ('hot' if kind == 'hot' else 'dir/hot')
        hot.write_bytes(b'%016d' % 0); (project / 'other').write_text('0')
        cmd = ['nice', str(root / '.six/six'), 'build']; env = {**os.environ, 'HOME': home}
        subprocess.run(cmd, cwd=project, env=env, capture_output=True)
        fd = os.open(hot, os.O_WRONLY)
        ino = libc.inotify_init1(os.O_NONBLOCK); libc.inotify_add_watch(ino, os.fsencode(hot), 0x10)
        counts = {}
        for trial in range(5):
            (project / 'other').write_text(str(trial + 1))
            try: os.read(ino, 4096)
            except BlockingIOError: pass
            proc = subprocess.Popen(cmd, cwd=project, env=env, stderr=subprocess.PIPE, text=True)
            os.pwrite(fd, b'%016d' % (trial + 1), 0)
            while proc.poll() is None:
                if select.select([ino], [], [], 0.005)[0]:
                    os.pwrite(fd, b'FINAL-%010d' % trial, 0); break
            err = proc.communicate()[1]
            if proc.returncode != 0:
                verdict = 'refused ' + err.strip().splitlines()[-1]
            else:
                said = subprocess.run(cmd, cwd=project, env=env, capture_output=True, text=True).stderr.strip().splitlines()[-1]
                stored = {f.read_bytes() for f in Path(home).glob('.cache/six-0.2/*/store/*/source') if f.is_file()} | {f.read_bytes() for f in Path(home).glob('.cache/six-0.2/*/store/*/source/hot')}
                verdict = ('consistent' if hot.read_bytes() in stored else 'STALE') + (' after unchanged' if said == 'unchanged' else ' after a rebuild')
            counts[verdict] = counts.get(verdict, 0) + 1
        print(f'{kind} source on {where}: {counts}', flush=True)
    finally:
        subprocess.run(['rm', '-rf', tmp, home])
