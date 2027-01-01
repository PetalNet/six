import os, sys, time, re
sys.path.insert(0, os.path.dirname(__file__))
from harness import *
which = sys.argv[1:]
def run(label, make, builds=2):
    if which and label.split()[0] not in which: return
    tmp = tempfile.mkdtemp(dir=str(root / 'probes'), prefix='run-')
    try:
        p = Project(tmp)
        pkg = p.dir / 'package'
        pkg.mkdir()
        t = time.time(); make(pkg); print(f'{label}: created in {time.time()-t:.1f}s', flush=True)
        # warm the plan so timings are about the directory
        p.build(['_unused = tool'], trace=False)
        for i in range(builds):
            t = time.time()
            text = HEADER.replace('BODY', '\n'.join('    ' + line for line in LIST))
            (p.dir / 'plan.roc').write_text(text) if i == 0 else None
            r = subprocess.run(['/usr/bin/time', '-v', str(root / '.six/six'), 'build'], cwd=p.dir, env={**os.environ, 'HOME': str(p.home)}, capture_output=True, text=True)
            rss = int(re.search(r'Maximum resident set size \(kbytes\): (\d+)', r.stderr).group(1)) // 1024
            lines = [l for l in r.stderr.splitlines() if l.startswith('six:') or 'error' in l or 'steps' in l or 'unchanged' in l]
            snap = p.cache() / 'snapshot'
            print(f'{label} build {i}: {time.time()-t:.1f}s peak RSS of largest process {rss} MiB; {lines[-3:]}; snapshot {snap.stat().st_size if snap.exists() else None} bytes', flush=True)
    finally:
        subprocess.run(['rm', '-rf', tmp])
def files(n, namelen=8):
    def make(pkg):
        for i in range(n):
            d = pkg / ('%03d' % (i // 1000))
            if i % 1000 == 0: d.mkdir()
            open(d / (('%0' + str(namelen) + 'd') % i), 'w').close()
    return make
def sparse(sizes):
    def make(pkg):
        for i, s in enumerate(sizes):
            with open(pkg / f'big{i}', 'wb') as f: f.truncate(s)
    return make
run('20k-files', files(20_000))
run('400MB-one-file', sparse([400 << 20]))
run('600MB-three-files', sparse([200 << 20] * 3), 1)
run('201k-files', files(200_900), 1)

def mixed(n, big):
    def make(pkg):
        for i in range(n):
            d = pkg / ('%03d' % (i // 1000))
            if i % 1000 == 0: d.mkdir()
            with open(d / ('%08d' % i), 'w') as f: f.write('x')
        with open(pkg / 'zz-big', 'wb') as f: f.truncate(big)
    return make
# 100,000 one-byte files cost 1024 bytes each in the archive; with 420 MiB of content the archive passes 512 MiB.
run('overhead-100k-small-plus-420MB', mixed(100_000, 420 << 20), 1)
run('many-empty-dirs-200100', lambda pkg: [os.makedirs(pkg / ('%03d' % (i // 1000)) / ('%06d' % i)) for i in range(200_100)], 1)
