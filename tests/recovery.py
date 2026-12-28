"""Kill the platform at every mutating syscall of a successful action, then retry."""
from collections import Counter
import json
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile


worker, store, request = map(Path, sys.argv[1:])
syscalls = 'mkdirat,openat,write,writev,pwrite64,pwritev,renameat,renameat2,unlinkat,fchmod,clone,clone3,vfork,fork'
with tempfile.TemporaryDirectory(dir=store) as scratch:
    root = Path(scratch)
    command = [worker.resolve(), root, request]
    trace = ['strace', '-o', root / 'trace', '-e', 'trace=' + syscalls]
    action = json.loads(request.read_text())['run']
    for item in action['inputs']:
        shutil.copytree(store / item['key'], root / item['key'], dirs_exist_ok=True)
    key = subprocess.check_output(trace + command, text=True)
    result = root / key / action['output']
    expected = result.read_bytes(), result.stat().st_mode
    counts = Counter()
    tested = 0
    for line in (root / 'trace').read_text().splitlines():
        op = line.partition('(')[0]
        counts[op] += 1
        if op not in syscalls.split(',') or ' = -1 ' in line or (op == 'openat' and 'O_CREAT' not in line):
            continue
        shutil.rmtree(root / key)
        (root / ('lock-' + key)).unlink()
        injection = f'inject={op}:signal=SIGKILL:when={counts[op]}'
        killed = subprocess.run(trace + ['-e', injection] + command, stdout=subprocess.PIPE)
        assert killed.returncode == -signal.SIGKILL, injection
        if (root / key).exists():
            assert (result.read_bytes(), result.stat().st_mode) == expected
        assert subprocess.check_output(command, text=True) == key
        assert (result.read_bytes(), result.stat().st_mode) == expected
        assert not (root / ('pending-' + key)).exists(), injection
        tested += 1
    assert tested and counts['renameat'] + counts['renameat2']
    leftover = root / ('pending-' + key) / 'out' / 'private'
    leftover.mkdir(parents=True)
    (leftover / 'file').touch()
    leftover.chmod(0)
    assert subprocess.check_output(command, text=True) == key
    assert not leftover.parent.parent.exists()
    print(f'Recovered at {tested} syscall boundaries')
