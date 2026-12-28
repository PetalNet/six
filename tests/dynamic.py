"""A library choice reads the output of a step that the same build has to run first."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp)
    shutil.copytree(root / 'runtime', project / 'runtime')
    subprocess.run(['cc', '-static', '-x', 'c', '-', '-o', 'emit'], cwd=project, check=True, text=True, input=r'''
#include <stdio.h>
int main(int argc, char **argv) {
    FILE *in = fopen(argv[1], "r"), *out = fopen(argv[2], "w");
    char word[64];
    if (!in || !out) return 1;
    while (fscanf(in, "%63s", word) == 1) fprintf(out, "%s\n", word);
    return fclose(out) != 0;
}
''')
    # One text step for each line of the file it is given.
    (project / 'expand.roc').write_text(r'''app [choose] { pf: platform "runtime/library.roc", roc: "0.1.0" }
choose : Str -> Str
choose = |input| {
    text = input.split_on("\"bytes\":\"").last() ?? ""
    words = (text.split_on("\"").first() ?? "").split_on("\\n").drop_if(|word| word == "")
    Str.join_with(words.map(|word| "word:${word}\t{\"text\":{\"bytes\":\"${word}\"}}"), "\n")
}
''')
    subprocess.run(['roc', 'build', 'expand.roc', '--output=expand'], cwd=project, check=True, stdout=subprocess.DEVNULL)
    (project / 'expand.roc').unlink()
    plan = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    Build.run!("list", ["./emit", "words", "/tmp/out/list"], [Build.source!("emit"), Build.source!("words")], "list")
    Build.choose!("expand", "", [READ])
    Build.finish!({})
}
'''

    def build(read, expected):
        source = project / 'plan.roc'
        if not source.exists() or source.read_text() != plan.replace('READ', read):
            source.write_text(plan.replace('READ', read))
        result = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-o', 'trace', root / '.six/six', 'build'],
                                cwd=project, env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120)
        assert expected in result.stderr, result.stderr
        store, = project.glob('.cache/six-0.2/*/store')
        words = sorted(b.decode() for b in (p.read_bytes() for p in store.glob('*/source')) if b.isalpha() and len(b) < 9)
        return (project / 'trace').read_text().count('execve("./emit"'), words

    listed = 'Build.produced("list", "list")'
    (project / 'words').write_text('alpha beta')
    assert build(listed, '1 choices, 5 steps') == (1, ['alpha', 'beta'])
    assert build(listed, 'unchanged')[0] == 0
    (project / 'words').write_text('alpha gamma')
    assert build(listed, '1 choices, 5 steps') == (1, ['alpha', 'beta', 'gamma'])
    # The step runs again, but its output and so the choice are the same.
    (project / 'words').write_text('alpha  gamma')
    assert build(listed, '0 choices, 5 steps')[0] == 1
    for read, error in [('Build.produced("absent", "list")', 'MissingDependency'),
                        ('Build.produced("list", "../list")', 'InvalidRead'),
                        ('"@list"', 'InvalidRead')]:
        build(read, error)
