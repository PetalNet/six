"""review11: give requests straight to .six/worker, with or without a cache."""
import hashlib, json, os, re, subprocess, tempfile
from pathlib import Path
from cachelib import root, PUBLIC
WORKER = os.environ.get('R11_WORKER', str(root / '.six/worker'))

class Stores:
    def __init__(self, work):
        self.work = Path(work)
        (self.work / 'seed').write_bytes(bytes.fromhex('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'))
        self.tool = {}
    def store(self, name): return self.work / ('store-' + name)
    def text(self, name, path, executable=True):
        req = self.work / 'req-text'
        req.write_bytes((b'\x01' if executable else b'\x00') + open(path, 'rb').read())
        return subprocess.run([WORKER, str(self.store(name)), str(req)], capture_output=True, text=True, check=True).stdout[:64]
    def request(self, name, files, output='tree'):
        """A step that makes a tree of pseudo-random files: files is [(size, name, mode)], size -1 for an empty directory."""
        tool = self.tool.get(name) or self.tool.setdefault(name, self.text(name, root / 'probes/gen'))
        argv = ['/t/gen', '/out'] + [str(x) for f in files for x in f]
        return {'run': {'argv': argv, 'env': [], 'inputs': [{'key': tool, 'output': 'source', 'path': '/t/gen'}], 'output': output, 'capture': False, 'root': 'work', 'tree': 'out'}}
    def run(self, name, req, cache=None, sign=False, popen=False, timed=False):
        path = self.work / ('req-%s-%d' % (name, os.getpid()))
        path.write_text(json.dumps(req))
        env = {'PATH': os.environ['PATH']}
        if cache:
            env.update(SIX_CACHE=str(cache), SIX_CACHE_PUBLIC_KEY=PUBLIC)
            if sign: env['SIX_CACHE_SIGNING_KEY'] = str(self.work / 'seed')
        cmd = ['nice', WORKER, str(self.store(name)), str(path)]
        if timed: cmd = ['/usr/bin/time', '-f', 'TIME %e s, %M kB', *cmd]
        if popen: return subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        r = subprocess.run(cmd, env=env, capture_output=True, text=True)
        return Result(r.returncode, r.stdout, r.stderr)
    def leftovers(self, name):
        """What a store holds besides entries and lock files, with sizes."""
        out = []
        for p in sorted(self.store(name).iterdir()):
            if re.fullmatch(r'[0-9a-f]{64}', p.name) or p.name.startswith('lock-'): continue
            size = sum(f.stat().st_size for f in p.rglob('*') if f.is_file()) if p.is_dir() else p.stat().st_size
            inner = sorted(f.name for f in p.iterdir()) if p.is_dir() else []
            out.append(f'{p.name[:16]}…{"/" if p.is_dir() else ""} {inner} {size >> 20} MiB')
        return out

class Result:
    def __init__(self, rc, out, err):
        self.rc, self.key, self.stalled, self.err = rc, out[:64], out[64:] == 'T', err
        self.ran = 'gen ran' in err
        m = re.search(r'TIME ([0-9.]+) s, (\d+) kB', err)
        self.seconds, self.rss_mb = (float(m.group(1)), int(m.group(2)) // 1024) if m else (None, None)
        self.note = '; '.join(l for l in err.strip().splitlines() if not l.startswith('TIME') and l != 'gen ran')[:120]

def tree_hash(path):
    """Names, kinds, executable bits, mtimes and bytes of everything under path."""
    h = hashlib.sha256()
    path = Path(path)
    for p in sorted(path.rglob('*')):
        st = p.lstat()
        # The digest file beside an output is written when the entry is stored; its time is not part of the result.
        mtime = 0 if p.relative_to(path).as_posix() == 'digest' else st.st_mtime_ns
        h.update(f'{p.relative_to(path)}\0{st.st_mode:o}\0{mtime}\0'.encode())
        if p.is_file() and not p.is_symlink():
            with open(p, 'rb') as f:
                while chunk := f.read(1 << 20): h.update(chunk)
    return h.hexdigest()[:16]
