"""Exercise project inputs and root isolation through the built driver."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as temp:
    project = Path(temp)
    (project / 'bin').mkdir()
    subprocess.run(['cc', '-static', '-x', 'c', '-', '-o', 'bin/check'], cwd=project, check=True, text=True, input=r'''
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (access("/probe", F_OK) == 0) return 1;
    FILE *input = fopen("/start", "r");
    if (!input || fgetc(input) != 'A') return 2;
    FILE *edit = fopen("/start", "w");
    if (argc == 1) {
        if (edit || access("/usr/bin/result", R_OK)) return 3;
        puts("read only");
        return 0;
    }
    if (!edit || fputs("edited", edit) < 0 || mkdir("/usr/bin", 0755)) return 4;
    FILE *out = fopen("/usr/bin/result", "w");
    return !out || fputs("result", out) < 0;
}
''')
    (project / 'start').write_bytes(b'A\0\xff')
    platform = os.path.relpath(root / 'runtime/main.roc', project)
    (project / 'plan.roc').write_text('''app [run!] { pf: platform "PLATFORM", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    inputs = [Build.source!("bin/check"), Build.source!("start")]
    Build.action!("start", ["/bin/check", "write"], inputs, {root: Writable, env: [], result: Tree("usr"), output: "usr"})
    again = [Build.source!("bin/check"), Build.source!("start"), Build.input("start", "usr", "usr")]
    Build.action!("verify", ["/bin/check"], again, {root: ReadOnly, env: [], result: Stdout, output: "message"})
    Build.finish!({})
}
'''.replace('PLATFORM', platform))
    subprocess.run(['roc', 'build', 'plan.roc', '--output=plan'], cwd=project, check=True)
    (project / 'plan.roc').unlink()
    keys = []
    for mode in ('auto', 'copy'):
        home = project / mode
        env = dict(os.environ, HOME=str(home))
        env.pop('SIX_COPY_ROOT', None)
        if mode == 'copy':
            env['SIX_COPY_ROOT'] = '1'
        command = [root / '.six/six', 'build']
        subprocess.run(['strace', '-qq', '-f', '-s', '4096', '-e', 'execve', '-o', 'trace', *command],
                       cwd=project, env=env, check=True, umask=0o077)
        trace = (project / 'trace').read_text()
        writable, = [line for line in trace.splitlines() if '"/bin/check", "write"' in line and '"--bind"' in line and '= 0' in line]
        if mode == 'copy':
            assert re.search(r'"--bind", "[^"]+/root-[a-f0-9]+", "/"', writable) and '"--overlay-src"' not in trace
        elif '"--tmp-overlay"' in trace and '"probe"]' in trace and 'execve("/probe"' in trace:
            assert '"--overlay"' in writable
        store, = home.glob('.cache/six-0.2/*/store')
        tree, = store.glob('*/usr')
        assert (tree / 'bin/result').read_text() == 'result'
        assert (tree / 'bin').stat().st_mtime_ns == 0
        message, = store.glob('*/message')
        assert message.read_bytes() == b'read only\n'
        assert b'A\0\xff' in [p.read_bytes() for p in store.glob('*/source')]
        keys.append((tree.parent.name, message.parent.name))
        result = subprocess.run(command, cwd=project, env=env, check=True, capture_output=True)
        assert b'unchanged' in result.stderr
    assert keys[0] == keys[1]
