"""Server: large entries that are damaged, change while sent, or are repaired by many clients; kill during an upload."""
import os, sys, threading, time
sys.path.insert(0, os.path.dirname(__file__))
from cachelib import *
s = Server()
try:
    key = 'a' * 64
    N = 24 << 20
    A, B = blob(N, 1), blob(N, 2)
    A, B = s.sign(key, A) + A, s.sign(key, B) + B
    entry = s.dir / key
    t = time.time(); r = s.put(key, A); t1 = time.time() - t
    t = time.time(); r2 = s.put(key, B); t2 = time.time() - t
    print(f'24 MiB: first upload {r!r} in {t1:.2f}s; second upload {r2!r} in {t2:.2f}s; first stays: {entry.read_bytes() == A}')
    def damage(kind):
        data = bytearray(A)
        if kind == 'last byte flipped': data[-1] ^= 1
        elif kind == 'byte flipped in the middle': data[N // 2] ^= 1
        elif kind == 'byte flipped in the signature': data[3] ^= 1
        elif kind == 'one byte appended': data += b'x'
        elif kind == 'last byte cut': data = data[:-1]
        elif kind == 'cut to 64 bytes': data = data[:64]
        elif kind == 'cut to 10 bytes': data = data[:10]
        elif kind == 'empty': data = b''
        entry.unlink(missing_ok=True); entry.write_bytes(bytes(data))
    for kind in ['last byte flipped', 'byte flipped in the middle', 'byte flipped in the signature', 'one byte appended', 'last byte cut', 'cut to 64 bytes', 'cut to 10 bytes', 'empty']:
        damage(kind)
        g = s.get(key)
        served = 'the damaged bytes' if isinstance(g, bytes) and g != A and g != B else 'nothing' if g is None else 'short' if isinstance(g, tuple) else 'VALID?' if g in (A, B) else g
        r = s.put(key, B)
        print(f'{kind:30s}: get serves {served}; upload of B answers {r!r}; entry is now B: {entry.read_bytes() == B}', flush=True)
    # many clients repair one damaged large entry at once
    bad = 0
    for round in range(3):
        damage('last byte flipped')
        out = []
        ts = [threading.Thread(target=lambda b=b: out.append(s.put(key, b))) for b in [A, B] * 4]
        for t in ts: t.start()
        for t in ts: t.join()
        final = entry.read_bytes() if entry.is_file() else None
        bad += final not in (A, B)
        print(f'  round {round}: replies {sorted(set(map(str, out)))}; valid entry afterwards: {final in (A, B)}; other names in the directory: {[n for n in s.entries() if n != key]}', flush=True)
    # the entry shrinks, grows or is rewritten while it is sent
    for change in ['cut to half', 'grown by 1 MiB', 'rewritten in place with other bytes', 'replaced by another valid entry']:
        entry.unlink(); entry.write_bytes(A)
        c = s.connect(30)
        c.sendall(b'G' + key.encode())
        head = c.recv(4, socket.MSG_WAITALL); want = int.from_bytes(head, 'little')
        got = bytearray(c.recv(1 << 16, socket.MSG_WAITALL))
        time.sleep(0.3)  # the server is blocked on a full socket now
        if change == 'cut to half': os.truncate(entry, len(A) // 2)
        elif change == 'grown by 1 MiB':
            with open(entry, 'ab') as f: f.write(bytes(1 << 20))
        elif change == 'rewritten in place with other bytes':
            with open(entry, 'r+b') as f: f.write(B)
        else:
            entry.unlink(); entry.write_bytes(B)
        t = time.time()
        while len(got) < want:
            try: piece = c.recv(1 << 20)
            except OSError as e: piece = b''
            if not piece: break
            got += piece
        c.close()
        got = bytes(got)
        what = 'all of A (valid)' if got == A else 'all of B (valid)' if got == B else f'{len(got)} of {want} bytes, then closed' if len(got) < want else 'the announced length, not a valid result'
        import hashlib
        print(f'entry {change:36s} while sent: client receives {what} after {time.time() - t:.1f}s', flush=True)
    print('server alive:', s.proc.poll() is None, 'peak RSS', s.rss_peak_mb(), 'MiB, threads', len(os.listdir(f'/proc/{s.pid}/task')))
    # kill the server while an upload is half sent
    c = s.connect(30)
    c.sendall(b'P' + ('b' * 64).encode() + len(A).to_bytes(4, 'little') + A[: len(A) // 2])
    time.sleep(0.5)
    held = s.unlinked_bytes()
    names = s.entries()
    s.proc.kill(); s.proc.wait()
    print(f'half an upload sent: server holds {held >> 20} MiB in a file without a name; names in the directory: {names}; after kill -9: {s.entries()}')
    c.close()
    s.start()
    print('restarted on the same directory: get of the earlier entry works:', s.get(key) in (A, B))
finally:
    s.stop()
