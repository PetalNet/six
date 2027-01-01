"""Round two, c08a3ce: a library program that comes from a step."""
import json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[1]
HEADER = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
BODY
    Build.finish!({})
}
'''
LIB = r'''app [choose] { pf: platform "runtime/library.roc", roc: "0.1.0" }
choose : Str -> Str
choose = |input| {
    text = input.split_on("\"bytes\":\"").last() ?? ""
    words = (text.split_on("\"").first() ?? "").split_on("\\n").drop_if(|word| word == "")
    Str.join_with(words.map(|word| "PREFIX:${word}\t{\"text\":{\"bytes\":\"${word}\"}}"), "\n")
}
'''
tmp = tempfile.mkdtemp(dir=str(root / 'probes'), prefix='run-')
try:
    project = Path(tmp) / 'project'; home = Path(tmp) / 'home'
    project.mkdir(); home.mkdir()
    shutil.copytree(root / 'runtime', project / 'runtime')
    shutil.copy(root / 'probes/cp', project / 'cp')
    def library(prefix, name='expand'):
        (project / 'lib.roc').write_text(LIB.replace('PREFIX', prefix))
        subprocess.run(['roc', 'build', 'lib.roc', f'--output={name}'], cwd=project, check=True, stdout=subprocess.DEVNULL)
        (project / 'lib.roc').unlink()
    library('word')
    (project / 'words').write_text('alpha\nbeta\n')
    def six(command, body, label, show=True):
        text = HEADER.replace('BODY', '\n'.join('    ' + line for line in body))
        plan = project / 'plan.roc'
        if not plan.exists() or plan.read_text() != text: plan.write_text(text)
        r = subprocess.run([str(root / '.six/six'), command], cwd=project, env={**os.environ, 'HOME': str(home)}, capture_output=True, text=True, timeout=300)
        lines = [l for l in r.stderr.strip().splitlines() if l.strip()]
        last = lines[-1][:160] if lines else ''
        if show: print(f'{label:66s} rc={r.returncode} {last!r}', flush=True)
        if 'EndOfStream' in last: print('   FULL STDERR:', lines[-8:], flush=True)
        return r.returncode, last, r.stderr
    build = lambda body, label, show=True: six('build', body, label, show)
    src = '_ = Build.source!("expand")'
    cp = 'cp = Build.source!("cp")'
    def choose(lib, arg='', reads='["words"]'): return f'Build.choose!({lib}, "{arg}", {reads})'
    P = lambda step, path: f'Build.produced("{step}", "{path}")'
    print('-- identity by bytes')
    build([choose('"expand"')], 'project file library')
    build([src, choose(P('source:expand', 'source'))], 'same program from a text step (expect 0 choices)')
    build([src, choose(P('source:expand', 'source'))], 'again (expect unchanged)')
    copy = 'Build.run!("copy", ["./cp", "lib", "/tmp/out/lib"], [cp, Build.input("source:expand", "source", "lib")], "lib")'
    build([src, cp, copy, choose(P('copy', 'lib'))], 'same program from a run step (expect 0 choices)')
    build([src, cp, copy, choose(P('copy', 'lib'))], 'again (expect unchanged)')
    tree = 'Build.action!("tree", ["./cp", "lib", "/out/bin/expand"], [cp, Build.input("source:expand", "source", "lib")], { root: Work, env: [], result: Tree("out"), output: "tree" })'
    build([src, cp, tree, choose(P('tree', 'tree/bin/expand'))], 'same program inside a tree output (expect 0 choices)')
    build([src, cp, copy, choose(P('copy', 'lib'), 'new')], 'run-step library, new argument (expect 1 choices)')
    print('-- a changed library program reruns its choices')
    library('term')
    rc, last, err = build([src, cp, copy, choose(P('copy', 'lib'), 'new')], 'library rebuilt with other output (expect 1 choices)')
    store, = home.glob('.cache/six-0.2/*/store')
    snap = json.loads((store.parent / 'snapshot').read_text())
    print('   steps declared now:', sorted({p.name for p in store.parent.glob('choice-v2-*')})[:0], [f['path'].split('/store/')[1][:8] for f in snap['files'] if '/store/' in f['path']][:0], 'ok' if rc == 0 else err[-300:])
    build([src, cp, copy, choose(P('copy', 'lib'), 'new')], 'again (expect unchanged)')
    (project / 'words').write_text('alpha\ngamma\n')
    build([src, cp, copy, choose(P('copy', 'lib'), 'new')], 'a read changed (expect 1 choices)')
    print('-- a program that cannot run')
    plain = 'Build.run!("plain", ["./cp", "lib", "/tmp/out/lib", "644"], [cp, Build.input("source:expand", "source", "lib")], "lib")'
    build([src, cp, plain, choose(P('plain', 'lib'), 'new')], 'same bytes without the executable bit, cached argument')
    build([src, cp, plain, choose(P('plain', 'lib'), 'fresh')], 'same bytes without the executable bit, new argument')
    print('-- paths and order')
    for path in ['../source', 'source/..', '', '/etc/passwd', 'source/x', 'digest', '.', 'source/', './source']:
        build([src, choose(P('source:expand', path), 'p')], f'produced("source:expand", {path!r})')
    build([cp, copy.replace('source:expand', 'source:cp'), choose(P('copy', 'digest'), 'p')], 'produced("copy", "digest")')
    build([src, choose(P('absent', 'source'), 'p')], 'step that does not exist')
    build([choose(P('source:expand', 'source'), 'p'), src], 'step declared after the call')
    build([src, choose(P('source:words', 'source'), 'p'), '_ = Build.source!("words")'], 'step declared after the call (2)')
    build([choose('"/etc/hostname"', 'p')], 'library "/etc/hostname"')
    build([choose('"sub/expand"', 'p')], 'library "sub/expand"')
    print('-- scans (six lock)')
    scan = lambda lib, reads='[]': f'Build.scan!("dep", {lib}, "arg", {reads})'
    six('lock', [scan('"missing-library"')], 'scan with a project file that does not exist')
    six('lock', [src, scan(P('source:expand', 'source'))], 'scan with produced("source:expand", "source")')
    six('lock', ['_ = Build.source!("words")', scan(P('lib', 'source'))], 'scan with produced("lib", "source"), no file "@lib"')
    shutil.copy(project / 'expand', project / '@lib')
    six('lock', ['_ = Build.source!("words")', scan(P('lib', 'source'))], 'scan with produced("lib", "source"), project file "@lib" exists')
    six('lock', [src, scan('"/source:expand\\tsource"')], 'scan with a hand-written "/step<TAB>path"')
    six('lock', [scan('"expand"', '["words"]')], 'scan with the project file library (control)')
finally:
    subprocess.run(['chmod', '-R', 'u+w', tmp]); subprocess.run(['rm', '-rf', tmp])
