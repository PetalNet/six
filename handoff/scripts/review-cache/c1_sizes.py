"""Server: results of one byte up to several 64 KiB pieces go in and come out unchanged; bad sizes are refused."""
import os, sys, time
sys.path.insert(0, os.path.dirname(__file__))
from cachelib import *
s = Server()
try:
    P = 1 << 16
    for i, n in enumerate([1, 448, P - 65, P - 64, P - 63, P - 1, P, P + 1, 2 * P - 64, 2 * P, 2 * P + 1, 3 * P + 12345, 5 << 20]):
        key = '%064x' % (i + 1)
        archive = blob(n, n)
        b = s.sign(key, archive) + archive
        r = s.put(key, b)
        entry = (s.dir / key).read_bytes() if (s.dir / key).is_file() else None
        g = s.get(key)
        print(f'archive of {n:8d} bytes: put {r!r}; entry is signature+archive: {entry == b}; get returns the same: {g == b}', flush=True)
    key = 'f' * 64
    # wrong signature at several sizes: nothing stored
    for n in [1, P, 3 * P + 1]:
        archive = blob(n, n)
        bad = bytes(64) + archive
        r1 = s.put(key, bad)
        tampered = bytearray(s.sign(key, archive) + archive); tampered[-1] ^= 1
        r2 = s.put(key, bytes(tampered))
        other = s.sign('e' * 64, archive) + archive
        r3 = s.put(key, other)
        print(f'{n:8d} bytes: zero signature {r1!r}; last byte flipped {r2!r}; signed for another key {r3!r}; entries for it: {key in s.entries()}')
    # announced sizes
    for label, n in [('64 (no archive)', 64), ('0', 0), ('2 GiB + 64 (the limit)', (2 << 30) + 64), ('2 GiB + 65', (2 << 30) + 65), ('4 GiB - 1', 2**32 - 1)]:
        c = s.connect(8)
        c.sendall(b'P' + key.encode() + n.to_bytes(4, 'little') + bytes(64))
        t = time.time()
        try: r = c.recv(1)
        except OSError as e: r = type(e).__name__
        print(f'announce {label}: server answered {r!r} after {time.time() - t:.1f}s')
        c.close()
    print('entries left:', len(s.entries()), 'server peak RSS', s.rss_peak_mb(), 'MiB')
finally:
    s.stop()
