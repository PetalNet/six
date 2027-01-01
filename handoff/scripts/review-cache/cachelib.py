"""review11: talk to `six cache` directly. The wire format is: operation, 64 hex key, 4-byte length, 64-byte signature, archive."""
import base64, hashlib, os, socket, subprocess, tempfile, time
from pathlib import Path
root = Path(__file__).resolve().parents[1]
SEED = bytes.fromhex('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')  # RFC 8032 test vector
PUBLIC = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'

class Server:
    def __init__(self, nofile=None, six=None):
        self.work = Path(tempfile.mkdtemp(dir=str(root / 'probes'), prefix='run-'))
        self.dir = Path(tempfile.mkdtemp(prefix='r11c', dir='/tmp'))  # short path for the socket; removed in stop()
        self.pem = self.work / 'key.pem'
        self.pem.write_text('-----BEGIN PRIVATE KEY-----\n' + base64.b64encode(bytes.fromhex('302e020100300506032b657004220420') + SEED).decode() + '\n-----END PRIVATE KEY-----\n')
        (self.work / 'seed').write_bytes(SEED)
        self.env = dict(os.environ, SIX_CACHE=str(self.dir), SIX_CACHE_PUBLIC_KEY=PUBLIC, HOME=str(self.work))
        self.six = six or str(root / '.six/six')
        self.nofile = nofile
        self.start()
    def start(self):
        pre = f'ulimit -n {self.nofile} && ' if self.nofile else ''
        self.proc = subprocess.Popen(['bash', '-c', pre + 'exec nice "$@"', 'x', self.six, 'cache'], cwd=self.work, env=self.env)
        t = time.time()
        while not (self.dir / 'socket').is_socket() or time.time() - t < 0.2:
            assert self.proc.poll() is None; time.sleep(0.02)
        self.pid = self.proc.pid
    def stop(self):
        self.proc.kill(); self.proc.wait()
        subprocess.run(['rm', '-rf', str(self.dir), str(self.work)])
    def sign(self, key, archive):
        d = self.work / ('digest-%d' % os.getpid())
        d.write_bytes(hashlib.sha256(b'six:cache:v1:' + key.encode() + archive).digest())
        return subprocess.run(['openssl', 'pkeyutl', '-sign', '-inkey', self.pem, '-rawin', '-in', d], check=True, capture_output=True).stdout
    def connect(self, timeout=20):
        c = socket.socket(socket.AF_UNIX); c.settimeout(timeout); c.connect(str(self.dir / 'socket')); return c
    def put(self, key, blob, timeout=60):
        try:
            with self.connect(timeout) as c:
                c.sendall(b'P' + key.encode() + len(blob).to_bytes(4, 'little') + blob)
                return c.recv(1)
        except OSError as e:
            return type(e).__name__
    def get(self, key, timeout=60):
        try:
            with self.connect(timeout) as c:
                c.sendall(b'G' + key.encode())
                n = c.recv(4, socket.MSG_WAITALL)
                if len(n) < 4: return None
                want = int.from_bytes(n, 'little'); got = bytearray()
                while len(got) < want:
                    piece = c.recv(min(1 << 20, want - len(got)))
                    if not piece: break
                    got += piece
                return bytes(got) if len(got) == want else ('short', want, len(got))
        except OSError as e:
            return type(e).__name__
    def entries(self):
        return sorted(n for n in os.listdir(self.dir) if n not in ('lock', 'socket'))
    def fds(self):
        out = []
        for n in os.listdir(f'/proc/{self.pid}/fd'):
            try: out.append(os.readlink(f'/proc/{self.pid}/fd/{n}'))
            except OSError: pass
        return out
    def unlinked_bytes(self):
        """Bytes the server holds in files that have no name (its unverified uploads)."""
        total = 0
        for n in os.listdir(f'/proc/{self.pid}/fd'):
            try:
                if '(deleted)' in os.readlink(f'/proc/{self.pid}/fd/{n}'): total += os.stat(f'/proc/{self.pid}/fd/{n}').st_size
            except OSError: pass
        return total
    def rss_peak_mb(self):
        for line in open(f'/proc/{self.pid}/status'):
            if line.startswith('VmHWM'): return int(line.split()[1]) // 1024

def blob(n, seed=1):
    """n deterministic bytes that do not repeat at any piece size."""
    out = bytearray(); h = hashlib.sha256(b'%d' % seed).digest(); i = 0
    while len(out) < n:
        out += hashlib.sha256(h + i.to_bytes(8, 'little')).digest() * 64; i += 1
    return bytes(out[:n])
