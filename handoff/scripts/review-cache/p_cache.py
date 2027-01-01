"""Cache server: descriptor exhaustion, 'the first result stays', and concurrent repair of a bad entry."""
import base64, hashlib, io, os, socket, subprocess, sys, tarfile, tempfile, threading, time
from pathlib import Path
root = Path(__file__).resolve().parents[1]
seed = bytes.fromhex('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')
public = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'
LIMIT = 40
with tempfile.TemporaryDirectory(dir=str(root / 'probes'), prefix='run-') as tmp:
    tmp = Path(tmp)
    cache = Path(tempfile.mkdtemp(prefix='r8c', dir='/tmp'))  # short path for the socket
    pem = tmp / 'key.pem'
    pem.write_text('-----BEGIN PRIVATE KEY-----\n' + base64.b64encode(bytes.fromhex('302e020100300506032b657004220420') + seed).decode() + '\n-----END PRIVATE KEY-----\n')
    def signed(key, name):
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w', format=tarfile.USTAR_FORMAT) as tar:
            tar.addfile(tarfile.TarInfo(name))
        (tmp / 'digest').write_bytes(hashlib.sha256(b'six:cache:v1:' + key.encode() + archive.getvalue()).digest())
        return subprocess.run(['openssl', 'pkeyutl', '-sign', '-inkey', pem, '-rawin', '-in', tmp / 'digest'], check=True, capture_output=True).stdout + archive.getvalue()
    def upload(key, blob, timeout=10):
        try:
            with socket.socket(socket.AF_UNIX) as c:
                c.settimeout(timeout)
                c.connect(str(cache / 'socket'))
                c.sendall(b'P' + key.encode() + len(blob).to_bytes(4, 'little') + blob)
                return c.recv(1)
        except Exception as e:
            return type(e).__name__
    def get(key):
        try:
            with socket.socket(socket.AF_UNIX) as c:
                c.settimeout(10)
                c.connect(str(cache / 'socket'))
                c.sendall(b'G' + key.encode())
                n = c.recv(4, socket.MSG_WAITALL)
                if len(n) < 4: return None
                return c.recv(int.from_bytes(n, 'little'), socket.MSG_WAITALL)
        except Exception as e:
            return type(e).__name__
    env = dict(os.environ, SIX_CACHE=str(cache), SIX_CACHE_PUBLIC_KEY=public, HOME=str(tmp))
    server = subprocess.Popen(['bash', '-c', f'ulimit -n {LIMIT} && exec "$@"', 'x', str(root / '.six/six'), 'cache'], cwd=tmp, env=env)
    try:
        while not (cache / 'socket').is_socket(): time.sleep(0.01)
        fds = lambda: len(os.listdir(f'/proc/{server.pid}/fd'))
        key = 'a' * 64
        A, B = signed(key, 'first'), signed(key, 'second')
        print('base fds', fds(), 'limit', LIMIT)
        print('upload A:', upload(key, A), '| upload B:', upload(key, B), '| entry is A:', (cache / key).read_bytes() == A)

        # 1. More clients than descriptors.
        idle = []
        for _ in range(3 * LIMIT):
            c = socket.socket(socket.AF_UNIX); c.setblocking(False)
            try: c.connect(str(cache / 'socket'))
            except BlockingIOError: pass
            idle.append(c)
        time.sleep(0.5)
        print('flood: server alive:', server.poll() is None, 'fds', fds())
        for c in idle: c.close()
        time.sleep(0.3)
        print('after flood: get returns A:', get(key) == A, 'server alive:', server.poll() is None)

        # 2. One descriptor short while a second result arrives for a valid entry.
        time.sleep(2.5)
        for spare in (5, 4, 3, 2, 1, 0):
            idle = []
            while fds() < LIMIT - 1 - spare:
                c = socket.socket(socket.AF_UNIX); c.connect(str(cache / 'socket')); idle.append(c); time.sleep(0.01)
            before = (cache / key).read_bytes()
            r = upload(key, B if before == A else A)
            after = (cache / key).read_bytes() if (cache / key).exists() else None
            print(f'valid entry, second upload with {spare + 1} descriptor(s) free: reply {r!r}; entry replaced: {after != before}; entry now: {"A" if after == A else "B" if after == B else after}')
            for c in idle: c.close()
            time.sleep(0.3)

        # 3. Many clients repair one bad entry at once.
        outside = tmp / 'outside'; outside.mkdir(); (outside / 'keep').write_text('keep')
        def corrupt(kind):
            path = cache / key
            subprocess.run(['rm', '-rf', str(path)])
            if kind == 'garbage file': path.write_bytes(b'x' * 200)
            elif kind == 'short file': path.write_bytes(b'x')
            elif kind == 'directory': (path / 'sub/deeper').mkdir(parents=True); (path / 'sub/file').write_text('f')
            elif kind == 'link to directory': path.symlink_to(outside)
            elif kind == 'fifo': os.mkfifo(path)
            elif kind == 'unreadable file': path.write_bytes(b'x' * 200); path.chmod(0)
            elif kind == 'unreadable valid': path.write_bytes(A); path.chmod(0)
        for kind in ['garbage file', 'short file', 'directory', 'link to directory', 'fifo', 'unreadable file', 'unreadable valid']:
            bad = 0; replies = set()
            for round in range(3):
                corrupt(kind)
                out = []
                ts = [threading.Thread(target=lambda b=b: out.append(upload(key, b))) for b in [A, B] * 6]
                for t in ts: t.start()
                for t in ts: t.join()
                replies |= set(map(str, out))
                final = None
                try:
                    final = (cache / key).read_bytes() if (cache / key).is_file() and not (cache / key).is_symlink() else None
                except PermissionError: pass
                if final not in (A, B): bad += 1
            leftovers = [n for n in os.listdir(cache) if n not in ('lock', 'socket', key)]
            served = get(key) in (A, B)
            print(f'repair of {kind:18s}: served afterwards: {served}; replies {sorted(replies)}; rounds ending without a valid entry: {bad}/3; outside kept: {(outside / "keep").exists()}; stray files: {leftovers[:3]}')
        print('server alive at end:', server.poll() is None)
    finally:
        server.terminate(); server.wait(timeout=5)
        subprocess.run(['rm', '-rf', str(cache)])
