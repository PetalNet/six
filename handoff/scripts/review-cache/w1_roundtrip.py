"""Worker and server: a result is published from one empty store and restored into another without running the tool,
at sizes around the 64 KiB piece of the new code. usage: w1_roundtrip.py [big]"""
import os, sys, tempfile, time
sys.path.insert(0, os.path.dirname(__file__))
from cachelib import *
from workerlib import *
big = 'big' in sys.argv
s = Server()
st = Stores(s.work)
try:
    P = 1 << 16
    cases = [('1 byte', [(1, 'f', 644)]), ('archive one byte short of a piece', [(P - 2048 - 512, 'f', 644)]), ('archive exactly one piece', [(P - 2048, 'f', 755)]),
             ('archive one block over a piece', [(P - 2048 + 1, 'f', 644)]), ('archive exactly two pieces', [(2 * P - 2048, 'f', 644)]),
             ('mixed tree', [(200000, 'bin/tool', 755), (0, 'empty', 644), (-1, 'dir/empty', 0), (70000, 'a/b/c/data', 600), (3 << 20, 'lib/big', 644)]),
             ('5 MiB', [(5 << 20, 'f', 644)])]
    if big: cases = [('270 MiB (over the old limit)', [(270 << 20, 'big', 755), (1000, 'small', 644)])]
    for label, files in cases:
        req = st.request('a', files)
        a = st.run('a', req, s.dir, sign=True, timed=True)
        entry = s.dir / a.key
        size = entry.stat().st_size if entry.exists() else None
        b = st.run('b', st.request('b', files), s.dir, timed=True)
        same = a.rc == 0 and b.rc == 0 and a.key == b.key and tree_hash(st.store('a') / a.key) == tree_hash(st.store('b') / b.key)
        digest = same and (st.store('a') / a.key / 'digest').read_text() == (st.store('b') / b.key / 'digest').read_text()
        print(f'{label}: publish rc={a.rc} ran={a.ran} {a.seconds}s {a.rss_mb} MiB {a.note!r}; entry {size} bytes (archive {size - 64 if size else None}, {(size - 64) / P if size else 0:.3f} pieces)\n'
              f'    restore rc={b.rc} ran tool={b.ran} stalled={b.stalled} {b.seconds}s {b.rss_mb} MiB {b.note!r}; stores identical: {same}; digest identical: {digest}; left in stores: {st.leftovers("a") + st.leftovers("b")}', flush=True)
        if big:
            allowance = 5 + (size - 64) / (8 << 20)
            print(f'    allowance for this transfer: {allowance:.0f}s; server peak RSS {s.rss_peak_mb()} MiB; names in cache dir: {len(s.entries())}')
            # a third store while the entry is damaged near its end: miss, rebuild, and the upload repairs the entry
            with open(entry, 'r+b') as f:
                f.seek(size - 5000); f.write(b'X')
            c = st.run('c', st.request('c', files), s.dir, sign=True, timed=True)
            good = st.run('d', st.request('d', files), s.dir, timed=True)
            print(f'    entry damaged near its end: build rc={c.rc} ran tool={c.ran} stalled={c.stalled} {c.seconds}s {c.note!r}; then a fourth store: rc={good.rc} ran tool={good.ran} {good.seconds}s; all four identical: {len({tree_hash(st.store(n) / a.key) for n in "abcd"}) == 1}')
finally:
    subprocess.run(['chmod', '-R', 'u+w', str(s.work)])
    s.stop()
