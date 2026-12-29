"""A step in the plain sandbox mounts inputs read-only at absolute paths and can publish a tree."""
import ctypes
import os
from pathlib import Path
import resource
import select
import shutil
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp)
    shutil.copytree(root / 'runtime', project / 'runtime')
    subprocess.run(['cc', '-static', '-x', 'c', '-', '-o', 'probe'], cwd=project, check=True, text=True, input=r'''
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>
int main(int argc, char **argv) {
    char cwd[64], text[64] = "";
    if (!strcmp(argv[1], "limits")) {
        struct rlimit files;
        return getrlimit(RLIMIT_NOFILE, &files) || printf("%lu %lu\n", (unsigned long)files.rlim_cur, (unsigned long)files.rlim_max) < 0;
    }
    if (!strncmp(argv[1], "sleep", 5)) return sleep(60);
    if (!strcmp(argv[1], "fail")) return puts("said before failing") < 0 || fflush(stdout) || 5;
    FILE *in = fopen(argv[1], "r");
    if (!in || !fgets(text, sizeof text, in)) return 2;
    text[strcspn(text, "\n")] = 0;
    // Mounted inputs cannot be changed, and the root holds nothing else.
    if (fopen(argv[1], "a") || fopen("/opt/tool/probe", "a") || access("/usr", F_OK) == 0) return 3;
    if (!getcwd(cwd, sizeof cwd) || strcmp(cwd, "/tmp/work")) return 4;
    if (argc == 2) return puts(text) < 0;
    FILE *out = fopen(argv[2], "w");
    return !out || fprintf(out, "%s seen", text) < 0 || fclose(out);
}
''')
    (project / 'data').write_text('first')
    header = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    probe = Build.input("source:probe", "source", "/opt/tool/probe")
    _ = Build.source!("probe")
    _ = Build.source!("data")
BODY
    Build.finish!({})
}
'''

    def build(body, expected):
        text = header.replace('BODY', '\n'.join('    ' + line for line in body))
        if not (project / 'plan.roc').exists() or (project / 'plan.roc').read_text() != text:
            (project / 'plan.roc').write_text(text)
        result = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-o', 'trace', root / '.six/six', 'build'],
                                cwd=project, env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120)
        assert expected in result.stderr, result.stderr
        assert (result.returncode == 0) == (expected.endswith('steps') or expected == 'unchanged'), result.stderr
        return (project / 'trace').read_text().count('execve("/opt/tool/probe"')

    def tree(path='out/tree', output='tree', data='"/opt/share/data"'):
        action = f'{{ root: Work, env: [], result: Tree("{path}"), output: "{output}" }}'
        inputs = f'[probe, Build.input("source:data", "source", {data})]'
        return f'Build.action!("tree", ["/opt/tool/probe", "/opt/share/data", "/{path}/note"], {inputs}, {action})'

    read = ('Build.action!("read", ["/opt/tool/probe", "/in/note"], [probe, Build.input("tree", "tree", "/in")], '
            '{ root: Work, env: [], result: Stdout, output: "message" })')
    assert build([tree(), read], '0 choices, 4 steps') == 2
    store, = project.glob('.cache/six-0.2/*/store')
    note, = store.glob('*/tree/note')
    message, = store.glob('*/message')
    assert note.read_text() == 'first seen' and message.read_text() == 'first seen\n'
    # Each step's output is stored with the digest that later keys use for it.
    assert all(len((entry / 'digest').read_text()) == 64 for entry in (note.parents[1], message.parent))

    # A text that changes reruns the step that reads it. The step after it sees
    # the same tree, so it does not run again.
    (project / 'data').write_text('first\nand more')
    assert build([tree(), read], '0 choices, 4 steps') == 1

    # A project directory is one input: its files, their modes and nothing else.
    package = project / 'package'
    (package / 'bin').mkdir(parents=True)
    (package / 'bin/tool').write_text('nested')
    (package / 'bin/tool').chmod(0o755)
    (package / 'notes').write_text('plain')
    listing = ['_ = Build.source!("package")',
               'Build.action!("nested", ["/opt/tool/probe", "/opt/package/bin/tool"], [probe, Build.input("source:package", "source", "/opt/package")], '
               '{ root: Work, env: [], result: Stdout, output: "nested" })']
    assert build(listing, '0 choices, 4 steps') == 1
    stored, = store.glob('*/source/bin/tool')
    assert stored.stat().st_mode & 0o777 == 0o755 and (stored.parents[1] / 'notes').stat().st_mode & 0o777 == 0o644
    assert sorted(p.name for p in stored.parents[1].iterdir()) == ['bin', 'notes']
    assert build(listing, 'unchanged') == 0
    # An edit, a new file and a changed mode each give the step a different input.
    (package / 'notes').write_text('other')
    assert build(listing, '0 choices, 4 steps') == 1
    (package / 'bin/extra').write_text('')
    assert build(listing, '0 choices, 4 steps') == 1
    (package / 'bin/extra').chmod(0o755)
    assert build(listing, '0 choices, 4 steps') == 1
    # Times alone change nothing, and a file that goes away does.
    os.utime(package / 'notes', (1, 1))
    assert build(listing, '0 choices, 4 steps') == 0
    (package / 'notes').unlink()
    assert build(listing, '0 choices, 4 steps') == 1
    # A link is not followed out of the project, wherever on the path it is.
    (package / 'bin/link').symlink_to('/etc/hostname')
    assert build(listing, 'NotRegular') == 0
    (package / 'bin/link').unlink()
    (project / 'outside').symlink_to(package)
    assert build([line.replace('source:package', 'source:outside').replace('"package"', '"outside"') for line in listing], 'NotRegular') == 0
    assert build([line.replace('source:package', 'source:outside/bin').replace('"package"', '"outside/bin"') for line in listing], 'NotDir') == 0

    # A directory too large or with too many files is refused before it is all read.
    def other(name):
        return [line.replace('package/bin/tool', f'{name}/first').replace('package', name) for line in listing]

    (project / 'large').mkdir()
    (project / 'large/first').write_text('small')
    os.truncate(os.open(project / 'large/second', os.O_CREAT | os.O_WRONLY), 600 << 20)
    start = time.monotonic()
    assert build(other('large'), 'StreamTooLong') == 0 and time.monotonic() - start < 20
    (project / 'many').mkdir()
    for i in range(200_001):
        os.close(os.open(project / f'many/{i}', os.O_CREAT | os.O_WRONLY))
    assert build(other('many'), 'TooManyFiles') == 0
    shutil.rmtree(project / 'many')
    # A deep directory builds whatever number of open files the shell allows at first.
    deep = project / 'deep'
    bottom = deep / '/'.join('d' * 300)
    bottom.mkdir(parents=True)
    (deep / 'first').write_text('top')
    (bottom / 'file').write_text('bottom')
    (project / 'plan.roc').write_text(header.replace('BODY', '\n'.join('    ' + line for line in other('deep'))))
    result = subprocess.run([root / '.six/six', 'build'], cwd=project, env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120,
                            preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (256, resource.getrlimit(resource.RLIMIT_NOFILE)[1])))
    assert result.returncode == 0 and '0 choices, 4 steps' in result.stderr, result.stderr
    kept, = store.glob('*/source/' + '/'.join('d' * 300) + '/file')
    assert kept.read_text() == 'bottom'

    # A step that fails is named, and what it wrote to a captured output is shown.
    failing = ['Build.action!("complain", ["/opt/tool/probe", "fail"], [probe], { root: Work, env: [], result: Stdout, output: "log" })']
    assert build(failing, 'said before failing\nerror: ActionFailed\nsix: step complain failed\nsix: WorkerFailed') == 1

    # A driver that is killed leaves no step running.
    marker = f'sleep-{os.getpid()}'

    def sleeping():
        found = []
        for entry in Path('/proc').iterdir():
            try:
                if entry.name.isdigit() and marker.encode() in (entry / 'cmdline').read_bytes().split(b'\0'):
                    found.append(entry.name)
            except OSError:
                pass
        return found

    (project / 'plan.roc').write_text(header.replace('BODY', f'    Build.action!("wait", ["/opt/tool/probe", "{marker}"], [probe], {{ root: Work, env: [], result: Stdout, output: "log" }})'))
    driver = subprocess.Popen([root / '.six/six', 'build'], cwd=project, env={**os.environ, 'HOME': tmp}, stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 60
    while not sleeping():
        assert driver.poll() is None and time.monotonic() < deadline
        time.sleep(0.05)
    driver.kill()
    driver.wait()
    deadline = time.monotonic() + 5
    while sleeping():
        assert time.monotonic() < deadline, 'the step outlived its driver'
        time.sleep(0.05)

    # Every step gets the same limits on open files, whatever the shell allows.
    build(['Build.action!("limits", ["/opt/tool/probe", "limits"], [probe], { root: Work, env: [], result: Stdout, output: "limits" })'], '0 choices, 3 steps')
    hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
    seen = set()
    for soft in (256, 4096):
        home = project / f'home-{soft}'
        result = subprocess.run([root / '.six/six', 'build'], cwd=project, env={**os.environ, 'HOME': str(home)}, capture_output=True, text=True,
                                timeout=120, preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard)))
        assert result.returncode == 0, result.stderr
        output, = home.glob('.cache/six-0.2/*/store/*/limits')
        seen.add(output.read_text())
    expected = min(hard, 65536)
    assert seen == {f'{expected} {expected}\n'}, seen

    for body, error in [
        ([tree(), read.replace('"tree", "tree"', '"tree", "digest"')], 'InvalidInput'),
        ([tree(data='"/out/tree/data"')], 'InvalidPath'),
        ([tree(data='"/tmp/out/data"')], 'InvalidPath'),
        ([tree(data='"/proc/data"')], 'InvalidPath'),
        ([tree(data='"/opt/../data"')], 'InvalidPath'),
        ([tree(path='tmp/work')], 'InvalidTreeOutput'),
        ([tree(path='dev/shm')], 'InvalidTreeOutput'),
        ([tree(output='source')], 'InvalidOutput'),
        ([tree(output='digest')], 'InvalidOutput'),
    ]:
        assert build(body, error) == 0

    # A file rewritten while the driver reads it never becomes a result that the
    # next build calls unchanged. The writer pauses between writes, so the driver
    # sees a quiet file, and writes once more the moment the driver opens or
    # closes it: in the same clock tick as the driver's look, when it can.
    libc = ctypes.CDLL('libc.so.6')
    watch = libc.inotify_init1(os.O_NONBLOCK)
    data = project / 'data'
    data.write_bytes(b'%016d' % 0)
    libc.inotify_add_watch(watch, os.fsencode(data), 0x30)  # IN_OPEN | IN_CLOSE_NOWRITE
    writer = os.open(data, os.O_WRONLY)
    env = {**os.environ, 'HOME': tmp}
    for trial in range(12):
        (project / 'plan.roc').write_text(header.replace('BODY', f'    # {trial}\n    ' + tree()))
        try:
            os.read(watch, 4096)
        except BlockingIOError:
            pass
        driver = subprocess.Popen([root / '.six/six', 'build'], cwd=project, env=env, stderr=subprocess.PIPE, text=True)
        count = 0
        while driver.poll() is None:
            count += 1
            os.pwrite(writer, b'%016d' % count, 0)
            if select.select([watch], [], [], 0.02)[0]:
                os.pwrite(writer, b'last-%011d' % trial, 0)
                break
        errors = driver.communicate()[1]
        if driver.returncode != 0:
            assert 'InputChanged' in errors, errors
            continue
        again = subprocess.run([root / '.six/six', 'build'], cwd=project, env=env, capture_output=True, text=True)
        if 'unchanged' in again.stderr:
            assert any(p.read_bytes() == data.read_bytes() + b' seen' for p in store.glob('*/tree/note')), trial
