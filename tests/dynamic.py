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
    library = r'''app [choose] { pf: platform "runtime/library.roc", roc: "0.1.0" }
choose : Str -> Str
choose = |input| {
    text = input.split_on("\"bytes\":\"").last() ?? ""
    words = (text.split_on("\"").first() ?? "").split_on("\\n").drop_if(|word| word == "")
    Str.join_with(words.map(|word| "word:${word}\t{\"text\":{\"bytes\":\"${word}\"}}"), "\n")
}
'''

    def compile_library(source):
        (project / 'expand.roc').write_text(source)
        subprocess.run(['roc', 'build', 'expand.roc', '--output=expand'], cwd=project, check=True, stdout=subprocess.DEVNULL)
        (project / 'expand.roc').unlink()

    compile_library(library)
    header = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    emit = Build.source!("emit")
    _ = Build.source!("words")
BODY
    Build.finish!({})
}
'''

    def build(body, expected):
        text = header.replace('BODY', '\n'.join('    ' + line for line in body))
        source = project / 'plan.roc'
        if not source.exists() or source.read_text() != text:
            source.write_text(text)
        result = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-o', 'trace', root / '.six/six', 'build'],
                                cwd=project, env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120)
        assert expected in result.stderr, result.stderr
        assert (result.returncode == 0) == (expected.endswith('steps') or expected == 'unchanged'), result.stderr
        store, = project.glob('.cache/six-0.2/*/store')
        words = sorted(b.decode() for b in (p.read_bytes() for p in store.glob('*/source')) if b.isalpha() and len(b) < 9)
        return (project / 'trace').read_text().count('execve("./emit"'), words

    def emit(name, source):
        return f'Build.run!("{name}", ["./emit", "in", "/tmp/out/{name}"], [emit, {source}], "{name}")'

    listing = emit('list', 'Build.input("source:words", "source", "in")')

    def reading(read):
        return [listing, f'Build.choose!("expand", "", [{read}])']

    listed = reading('Build.produced("list", "list")')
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
        build(reading(read), error)

    # A step made by one choice feeds the read of the next, and a choice that
    # reads only the project stays cached when a produced file changes.
    (project / 'host').write_text('delta')
    chained = listed + [emit('again', 'Build.input("word:alpha", "source", "in")'),
                        'Build.choose!("expand", "second", [Build.produced("again", "again")])',
                        'Build.choose!("expand", "host", ["host"])']
    assert build(chained, '2 choices, 7 steps') == (1, ['alpha', 'beta', 'delta', 'gamma'])
    (project / 'words').write_text('alpha epsilon')
    assert build(chained, '1 choices, 7 steps')[0] == 1

    # The program of a choice can itself come from a step. It is known by its
    # bytes, so the graph it gave as a project file still counts.
    def staged(argument, step='source:expand', path='source'):
        return [listing, '_ = Build.source!("expand")',
                f'Build.choose!(Build.produced("{step}", "{path}"), "{argument}", [Build.produced("list", "list")])']
    assert build(staged(''), '0 choices, 6 steps')[0] == 0
    assert build(staged('other'), '1 choices, 6 steps')[0] == 0
    assert build(staged('other'), 'unchanged')[0] == 0
    # A program that changes is asked again, though it gives the same steps.
    compile_library(library.replace('"\\n")\n}', '"\\n").concat("\\n")\n}'))
    assert build(staged('other'), '1 choices, 6 steps')[0] == 0
    compile_library(library)
    assert build(staged('other'), '0 choices, 6 steps')[0] == 0
    build(staged('', step='absent'), 'MissingDependency')
    build(staged('', path='../source'), 'InvalidRead')

    # A step that fails, or steps that need each other, end the build by name.
    failing = [emit('list', 'Build.source!("host")'), 'Build.choose!("expand", "", [Build.produced("list", "list")])']
    assert build(failing, 'ActionFailed')[0] == 1
    cycle = [emit('one', 'Build.input("two", "two", "in")'), emit('two', 'Build.input("one", "one", "in")'),
             'Build.choose!("expand", "", [Build.produced("one", "one")])']
    assert build(cycle, 'InvalidGraph')[0] == 0
    # Everything declared before a read of a produced file is built first, so it
    # cannot take an input from a step declared after the read.
    forward = [emit('early', 'Build.input("later", "later", "in")'), *listed, emit('later', 'Build.input("source:words", "source", "in")')]
    build(forward, 'MissingDependency')

    # A line that is no step is a library's reason for giving none. The build
    # ends with it, without what could steer a terminal.
    compile_library('app [choose] { pf: platform "runtime/library.roc", roc: "0.1.0" }\n'
                    'choose : Str -> Str\nchoose = |_| "expand: these words are refused\\u(1b)[2J"\n')
    build(reading('"host"'), 'six: expand: these words are refused [2J\nsix: InvalidGraph')
