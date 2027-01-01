"""Worker against a scripted server: results that stop, stall, are damaged or are for another key; uploads that are not
taken; kills; and the downloaded file changing under the worker. usage: w2_failures.py [mode ...]"""
import os, signal, socket, sys, tempfile, threading, time
sys.path.insert(0, os.path.dirname(__file__))
from cachelib import *
from workerlib import *
only = sys.argv[1:]
SIZE = 48 << 20
FILES = [(SIZE, 'big', 755), (1000, 'small', 644)]

real = Server()
st = Stores(real.work)
a = st.run('a', st.request('a', FILES), real.dir, sign=True)
KEY = a.key
ENTRY = (real.dir / KEY).read_bytes()
SIG, ARCHIVE = ENTRY[:64], ENTRY[64:]
GOOD = tree_hash(st.store('a') / KEY)
real.proc.kill(); real.proc.wait()
print(f'published {len(ARCHIVE) >> 20} MiB archive for {KEY[:12]}; allowance for one transfer {5 + len(ARCHIVE) / (8 << 20):.0f}s', flush=True)

class Fake:
    """One behaviour for G and one for P."""
    def __init__(self, get, put='close'):
        self.dir = Path(tempfile.mkdtemp(prefix='r11f', dir='/tmp'))
        self.get, self.put, self.log, self.hold = get, put, [], []
        self.sock = socket.socket(socket.AF_UNIX); self.sock.bind(str(self.dir / 'socket')); self.sock.listen(16)
        threading.Thread(target=self.accept, daemon=True).start()
    def accept(self):
        while True:
            try: c, _ = self.sock.accept()
            except OSError: return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()
    def recv(self, c, n):
        got = bytearray()
        while len(got) < n:
            piece = c.recv(min(1 << 20, n - len(got)))
            if not piece: break
            got += piece
        return bytes(got)
    def serve(self, c):
        try:
            head = self.recv(c, 65)
            op = head[:1]
            if op == b'G':
                self.log.append('G'); g = self.get
                announce = len(ENTRY)
                if g == 'miss': c.close(); return
                if g == 'silent': self.hold.append(c); return
                t0 = time.time()
                def closed():
                    # When the worker gives up, it closes; that is the wait the stall cost.
                    try:
                        while c.recv(4096): pass
                    except OSError: pass
                    self.log.append(f'worker closed {time.time() - t0:.1f}s after its request')
                if g.startswith('announce:'):
                    c.sendall(int(g.split(':')[1]).to_bytes(4, 'little') + SIG); threading.Thread(target=closed, daemon=True).start(); self.hold.append(c); return
                body = bytearray(ENTRY)
                if g == 'tampered': body[64 + len(ARCHIVE) // 2] ^= 1
                if g == 'other-key': body = bytearray(OTHER)
                c.sendall(len(body).to_bytes(4, 'little'))
                if g in ('half-close', 'half-stall'):
                    c.sendall(body[: len(body) // 2])
                    if g == 'half-stall': threading.Thread(target=closed, daemon=True).start(); self.hold.append(c)
                    else: c.close()
                    return
                if g == 'valid-pause-before-last':
                    c.sendall(body[:-70000]); time.sleep(0.2); c.sendall(body[-70000:])
                else:
                    c.sendall(body)
                self.recv(c, 1); c.close()
            elif op == b'P':
                t = time.time(); p = self.put
                self.log.append('P')
                if p == 'close': c.close(); return
                if p == 'stall': self.hold.append(c); return
                n = int.from_bytes(self.recv(c, 4), 'little')
                if p == 'half-close': self.recv(c, n // 2); c.close(); return
                body = self.recv(c, n)
                self.log.append(f'P body {len(body)} bytes in {time.time() - t:.2f}s, same as the real entry: {body == ENTRY or body[64:] == ARCHIVE}')
                if p == 'no-reply': self.hold.append(c); return
                c.sendall(b'\x00' if p == 'reply-0' else b'\x01'); c.close()
        except OSError as e:
            self.log.append(type(e).__name__)
    def stop(self):
        self.sock.close()
        for c in self.hold: c.close()
        subprocess.run(['rm', '-rf', str(self.dir)])

OTHER = None
def other():
    key2 = 'c' * 64
    return real.sign(key2, ARCHIVE) + ARCHIVE
OTHER = other()

def case(label, get, put='close', sign=False, expect_ran=True):
    if only and label.split()[0] not in only: return
    f = Fake(get, put)
    name = label.split()[0]
    t = time.time()
    r = st.run(name, st.request(name, FILES), f.dir, sign=sign)
    took = time.time() - t
    ok = r.rc == 0 and r.key == KEY and tree_hash(st.store(name) / KEY) == GOOD
    time.sleep(0.2)
    print(f'{label}\n    worker rc={r.rc} in {took:.1f}s; ran tool={r.ran}; says stalled={r.stalled}; stderr {r.note!r}; store correct: {ok}; left: {st.leftovers(name)}; server saw {f.log}', flush=True)
    f.stop()
    subprocess.run(['chmod', '-R', 'u+w', str(st.store(name))]); subprocess.run(['rm', '-rf', str(st.store(name))])

try:
    case('announce-2GiB: the largest length and a signature, then nothing', 'announce:%d' % ((2 << 30) + 64)) if 'announce-2GiB:' in only else None
    case('miss: no entry', 'miss')
    case('valid: the real entry (control)', 'valid', expect_ran=False)
    case('half-close: half a result, then the connection ends', 'half-close')
    case('tampered: one byte changed in the middle', 'tampered')
    case('other-key: a result the key signed for another action', 'other-key')
    case('half-stall: half a result, then nothing', 'half-stall')
    case('announce-64MiB: a length and a signature, then nothing', 'announce:%d' % ((64 << 20) + 64))
    case('put-taken: upload read and acknowledged (control, times the upload)', 'miss', 'ok', sign=True)
    case('put-half-close: upload read to half, then closed', 'miss', 'half-close', sign=True)
    case('put-reply-0: upload refused', 'miss', 'reply-0', sign=True)
    case('put-stall: upload never read', 'miss', 'stall', sign=True)
    case('put-no-reply: upload read, never acknowledged', 'miss', 'no-reply', sign=True)

    # kills: what a store holds after the worker dies in a download and in an upload
    for label, get, put, sign in [('kill-get', 'half-stall', 'close', False), ('kill-put', 'miss', 'stall', True)]:
        if only and label not in only: continue
        f = Fake(get, put)
        p = st.run(label, st.request(label, FILES), f.dir, sign=sign, popen=True)
        deadline = time.time() + 30
        while time.time() < deadline and not (('G' in f.log and get != 'miss') or 'P' in f.log): time.sleep(0.05)
        time.sleep(1.0)
        subprocess.run(['pkill', '-KILL', '-P', str(p.pid)]); p.kill(); p.wait()
        left = st.leftovers(label)
        f.stop()
        again = st.run(label, st.request(label, FILES))
        print(f'{label}: worker killed with -9 during the {"download" if get != "miss" else "upload"}: store holds {left}\n    the same step again without a cache: rc={again.rc}; store holds {st.leftovers(label)}', flush=True)
        subprocess.run(['chmod', '-R', 'u+w', str(st.store(label))]); subprocess.run(['rm', '-rf', str(st.store(label))])

    # the downloaded file shrinks, or changes, once it is complete (needs write access to the store)
    for label, action in [('shrink', 'cut to nothing'), ('rewrite', 'overwritten with zeros')]:
        if only and label not in only: continue
        outcomes = []
        for attempt in range(3):
            f = Fake('valid-pause-before-last')
            p = st.run(label, st.request(label, FILES), f.dir, popen=True)
            path = st.store(label) / ('pending-' + KEY) / 'download'
            deadline = time.time() + 30; hit = False
            while time.time() < deadline and p.poll() is None:
                try:
                    if os.path.getsize(path) == len(ARCHIVE):
                        if label == 'shrink': os.truncate(path, 0)
                        else:
                            with open(path, 'r+b') as fh:
                                fh.seek(1024 + (1 << 20)); fh.write(bytes(4 << 20))
                        hit = True; break
                except OSError: pass
            out, err = p.communicate()
            rc = p.returncode
            good = rc == 0 and tree_hash(st.store(label) / KEY) == GOOD
            outcomes.append(f'worker rc={rc}{" (signal %s)" % signal.Signals(-rc).name if rc < 0 else ""}, ran tool={"gen ran" in err}, store correct={good if rc == 0 else None}, stderr={err.strip().splitlines()[-1:] }')
            f.stop()
            subprocess.run(['chmod', '-R', 'u+w', str(st.store(label))]); subprocess.run(['rm', '-rf', str(st.store(label))]); st.tool.pop(label, None)
        print(f'{label}: download {action} once complete:\n    ' + '\n    '.join(outcomes), flush=True)
finally:
    subprocess.run(['chmod', '-R', 'u+w', str(real.work)])
    real.stop()
