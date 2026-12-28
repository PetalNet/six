"""A step in the plain sandbox mounts inputs read-only at absolute paths and can publish a tree."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp)
    shutil.copytree(root / 'runtime', project / 'runtime')
    subprocess.run(['cc', '-static', '-x', 'c', '-', '-o', 'probe'], cwd=project, check=True, text=True, input=r'''
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    char cwd[64], text[64] = "";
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
        (project / 'plan.roc').write_text(header.replace('BODY', '\n'.join('    ' + line for line in body)))
        result = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-o', 'trace', root / '.six/six', 'build'],
                                cwd=project, env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120)
        assert expected in result.stderr, result.stderr
        assert (result.returncode == 0) == expected.endswith('steps'), result.stderr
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
