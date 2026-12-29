"""Compile a plan and a library, then exercise cold, saved and renamed builds."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from time import perf_counter

root = Path(__file__).resolve().parents[1]


def compile_program(project, name, body):
    if name == 'plan':
        platform = os.path.relpath(root / 'runtime/main.roc', project)
        source = f'app [run!] {{ pf: platform "{platform}", roc: "0.1.0" }}\nimport pf.Kernel\nrun! : Str => I32\nrun! = |_arg| {{\n{body}\n    0\n}}\n'
    else:
        platform = os.path.relpath(root / 'runtime/library.roc', project)
        source = f'app [choose] {{ pf: platform "{platform}", roc: "0.1.0" }}\nchoose : Str -> Str\nchoose = |request| {{\n{body}\n}}\n'
    (project / f'{name}.roc').write_text(source)
    subprocess.run(['roc', 'build', f'{name}.roc', '--opt=speed', f'--output={name}'], cwd=project, check=True)
    (project / f'{name}.roc').unlink()


def build(project, expected, trace=False):
    command = [root / '.six/six', 'build']
    if trace:
        command = ['strace', '-f', '-qq', '-e', 'trace=execve', '-o', 'exec.log', *command]
    start = perf_counter()
    result = subprocess.run(command, cwd=project, env={**os.environ, 'HOME': str(project)},
                            timeout=180, text=True, stderr=subprocess.PIPE)
    elapsed = perf_counter() - start
    print(f'{elapsed:.3f}s {result.stderr.strip()}', flush=True)
    assert result.returncode == 0 and expected in result.stderr.splitlines()
    if trace:
        calls = (project / 'exec.log').read_text()
        assert 'execve("./seed"' not in calls
        assert calls.count('execve("/app"') == 2
        # A step whose result is in the store starts no worker.
        assert '/worker"' not in calls
    return elapsed


def graph():
    for name, commit, digest in [
        ('bootstrap-seeds', 'cedec6b8066d1db229b6c77d42d120a23c6980ed', '257cf7d7b7b1e9440e7b3f843b223db21e059545e37392bfa27662acc5ea843f'),
        ('stage0-posix-x86', '3b9c2bb6d4155e4f2e5f642b5e0f59255dfc5934', '561b40bfe81dde93fdbe5d2141108805f3fbcbbff11bcfd30a685da4a7a43e44'),
    ]:
        yield name + '\t' + json.dumps({'fetch': dict(url=f'https://codeload.github.com/oriansj/{name}/tar.gz/{commit}', sha256=digest, strip=1)})
    for i in range(2, 1670):
        args = ['./seed', 'input', f'/tmp/out/task{i}']
        inputs = [dict(key='@bootstrap-seeds', output='source/POSIX/x86/hex0-seed', path='seed'),
                  dict(key='@stage0-posix-x86', output='source/hex0_x86.hex0', path='input')]
        yield f'task{i}\t' + json.dumps({'run': dict(argv=args, inputs=inputs, env=[], capture=False, output=f'task{i}')})


with tempfile.TemporaryDirectory() as temp:
    project = Path(temp)
    library = r'''
    lines = (request.split_on("\t").first() ?? "").split_on("\n").drop_first(1).map(|line| Str.join_with(line.split_on("|"), "\t"))
    Str.join_with(lines, "\n")'''
    compile_program(project, 'actions', library)
    (project / 'settings').write_text('debug')
    steps = list(graph())
    calls = []
    for i in range(267):
        label = 'test-job' if i < 4 else 'other'
        batch = steps[i*1670//267:(i+1)*1670//267]
        text = '\n'.join([f'{label}:{i}', *batch]).replace('\t', '|')
        query = 'actions\t' + text + ('\tsettings' if i == 7 else '')
        calls.append(f'    _ = Kernel.call!({json.dumps(query)})')
    calls.append('    _ = Kernel.call!("done")')
    plan = '\n'.join(calls)
    compile_program(project, 'plan', plan)
    build(project, '267 choices, 1670 steps')
    store, = project.glob('.cache/six-0.2/*/store')
    before = {p: p.stat().st_ino for p in store.glob('*/task*')}
    assert len(before) == 1668
    assert build(project, 'unchanged') < 0.1
    compile_program(project, 'plan', plan.replace('test-job', 'renamed'))
    build(project, '4 choices, 1670 steps', trace=True)
    assert before == {p: p.stat().st_ino for p in store.glob('*/task*')}
    (project / 'settings').write_text('other')
    build(project, '1 choices, 1670 steps')
    reordered = '\n'.join([calls[1], calls[0], *calls[2:]]).replace('test-job', 'renamed')
    compile_program(project, 'plan', reordered)
    build(project, '0 choices, 1670 steps')
    compile_program(project, 'actions', library.replace('Str.join_with(lines, "\\n")', 'Str.join_with(lines, "\\n").concat("\\n")'))
    build(project, '267 choices, 1670 steps')
    compile_program(project, 'plan', r'''    _ = Kernel.call!("actions\tdone")
    _ = Kernel.call!("actions\tdone")
    _ = Kernel.call!("done")''')
    build(project, '1 choices, 0 steps')
    snapshot = store.parent / 'snapshot'
    saved = snapshot.read_bytes()
    graphs = set(store.parent.glob('choice-*'))
    prefix = 'actions\tbad\n' + steps[1].replace('\t', '|') + '\n'
    task = steps[2].replace('\t', '|')
    for query, error in [
        (prefix + task.replace('@bootstrap-seeds', '@task2'), 'InvalidGraph'),
        (prefix + task.replace('@bootstrap-seeds', '@absent'), 'MissingDependency'),
        (prefix + task.replace('@bootstrap-seeds', 'a' * 64), 'ExpectedDependency'),
        (prefix + steps[1].replace('\t', '|').replace('"strip": 1', '"strip": 0'), 'DuplicateTask'),
        (prefix + 'broken', 'InvalidGraph'),
        ('../actions\tbad', 'InvalidLibrary'),
        ('actions\tbad\t../settings', 'InvalidRead'),
    ]:
        compile_program(project, 'plan', f'    _ = Kernel.call!({json.dumps(query)})\n    _ = Kernel.call!("done")')
        result = subprocess.run(['strace', '-f', '-qq', '-e', 'trace=execve', '-o', 'exec.log',
                                 root / '.six/six', 'build'], cwd=project, timeout=10,
                                env={**os.environ, 'HOME': str(project)}, text=True, stderr=subprocess.PIPE)
        assert result.returncode == 1 and error in result.stderr, result.stderr
        assert '/worker"' not in (project / 'exec.log').read_text()
        assert snapshot.read_bytes() == saved
        assert set(store.parent.glob('choice-*')) == graphs

    # A download kept whole is one file, and one kept as a program can be run.
    url = 'https://raw.githubusercontent.com/roc-lang/roc/0.1.0/src/glue/src/ZigGlue.roc'
    digest = '1863ef8ed10f4222f8ca4147fe8548c69cdb6618e380f7029df235704c1ca33b'
    kinds = [f'{kind}|' + json.dumps({'fetch': dict(url=url, sha256=digest, format=kind, strip=0)}) for kind in ('file', 'executable')]
    query = 'actions\t' + '\n'.join(['kinds', *kinds])
    compile_program(project, 'plan', f'    _ = Kernel.call!({json.dumps(query)})\n    _ = Kernel.call!("done")')
    build(project, '1 choices, 2 steps')
    kept = [p for p in store.glob('*/source') if p.is_file() and hashlib.sha256(p.read_bytes()).hexdigest() == digest]
    assert sorted(p.stat().st_mode & 0o777 for p in kept) == [0o644, 0o755]
