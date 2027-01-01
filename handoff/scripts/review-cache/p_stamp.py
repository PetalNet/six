"""Round two: files whose time is ahead of the clock (set by hand, or a clock that differs on a shared folder)."""
import os, sys, time
sys.path.insert(0, os.path.dirname(__file__))
from harness import *
SINGLE = ['_unused = tool', '_ = Build.source!("hot")']
with tmpdir() as tmp:
    p = Project(tmp)
    hot = p.dir / 'hot'
    hot.write_text('x')
    rc, last, runs, err = p.build(SINGLE, trace=False)
    print('warm-up', rc, last, flush=True)
    for ahead in [0.0, 0.5, 0.9, 2.5, 3600.0, 'whole+1', 'whole+2', 'whole+3']:
        hot.write_text('y%s' % ahead)
        time.sleep(0.05)
        now = time.time_ns()
        if isinstance(ahead, str):
            when = (now // 10**9 + int(ahead[-1]) + 1) * 10**9   # a whole second, 1..2, 2..3, 3..4 s ahead
            ahead = (when - now) / 1e9
        else:
            when = now + int(ahead * 1e9)
        os.utime(hot, ns=(now, when))
        t = time.time()
        rc, last, runs, err = p.build(SINGLE, trace=False)
        first = time.time() - t
        time.sleep(1.5)
        rc2, last2, _, _ = p.build(SINGLE, trace=False)
        print(f'mtime {ahead:6g} s ahead of the clock: build rc={rc} {last!r} after {first:.2f}s; same build 1.5 s later: rc={rc2} {last2!r}', flush=True)
