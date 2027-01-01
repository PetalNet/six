"""Round two: no concurrent writer at all. Build, edit a file keeping its size, build again at once.
Run with R8_DIR on a filesystem with one-second timestamps, and without it as a control."""
import os, sys, time
sys.path.insert(0, os.path.dirname(__file__))
from harness import *
SINGLE = ['_unused = tool', '_ = Build.source!("hot")']
with tmpdir() as tmp:
    p = Project(tmp)
    hot = p.dir / 'hot'
    hot.write_text('value-0')
    rc, last, runs, err = p.build(SINGLE, trace=False)
    missed = 0
    for trial in range(1, 9):
        hot.write_text('value-%d' % trial)
        rc, last, runs, err = p.build(SINGLE, trace=False)
        stored = sorted(f.read_text() for f in p.cache().glob('store/*/source') if f.is_file() and f.stat().st_size == 7)
        ok = 'value-%d' % trial in stored
        missed += not ok
        print(f'edit {trial}: build says {last!r}; store holds the new bytes: {ok}', flush=True)
        time.sleep(0.13)
    print(f'{os.environ.get("R8_DIR", "default filesystem")}: edits missed {missed}/8')
