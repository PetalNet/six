"""Replay a Six 0.1.2 stage0 graph against the platform, checking every artifact."""
import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def manifest(path):
    assert path.exists() and not path.is_symlink(), path
    if path.is_file():
        return path.read_bytes(), bool(path.stat().st_mode & 0o111)
    return {p.name: manifest(p) for p in path.iterdir()}


worker, project, events, store = map(Path, sys.argv[1:])
tasks = {t['name']: t for t in json.loads((project / '.out/plan.json').read_bytes())['tasks']}
hashes = {url: sha for sha, url in map(str.split, (project / 'six.lock').read_text().splitlines())}
names = {}
expected = {}
for line in events.open():
    e = json.loads(line)
    if e['event'] == 'task':
        names[e['id']] = e['name']
    elif e['event'] in ('cached', 'finished'):
        [output] = e['outputs']
        expected[names[e['id']]] = Path(output['path'])
assert e['event'] == 'done' and not e.get('error')
assert expected.keys() == {name for name, t in tasks.items() if t['action'] or t['fetch']}
store.mkdir(parents=True, exist_ok=True)
request = store / 'request.json'
keys = {}
for name, reference in expected.items():
    task = tasks[name]
    if f := task['fetch']:
        assert f['unpack'] == 'tar.gz'
        action = {'fetch': dict(url=f['url'], strip=f['strip'], sha256=hashes[f['url']])}
        output = f['path']
    else:
        a = task['action']
        assert a['toolchain'] == '\n' and not a['directory']
        [decl] = a['outputs']
        output = decl['path']
        inputs = [dict(key=keys[i['producer']], output=i['output'], path=i['path']) for i in a['inputs']]
        action = {'run': dict(argv=a['argv'], env=a['env'], inputs=inputs,
                              output=output, capture=a['stdout'] is not None)}
    request.write_text(json.dumps(action))
    keys[name] = subprocess.check_output([worker.resolve(), store, request], text=True)
    actual = store / keys[name] / output
    assert manifest(actual) == manifest(reference), name
    if name == '//stage0:source/bootstrap-seeds':
        with tempfile.TemporaryDirectory(dir=store) as empty:
            command = [worker.resolve(), empty, request]
            killed = subprocess.run(['strace', '-o', '/dev/null', '-e', 'inject=fchmod:signal=SIGKILL:when=1', *command])
            assert killed.returncode == -signal.SIGKILL
            assert not (Path(empty) / keys[name]).exists()
            retry = subprocess.check_output(command, text=True)
            assert manifest(Path(empty) / retry / output) == manifest(reference)
    if name == '//stage0:artifact/hex0':
        subprocess.run([sys.executable, Path(__file__).with_name('recovery.py'), worker, store, request], check=True)
    print(len(keys), name, flush=True)
