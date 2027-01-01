"""Round two: Build.scan! given Build.produced(...) when a project file happens to be called "@lib"."""
import os, shutil, subprocess, sys, tempfile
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
choose = |input| "ran with ${input}"
'''
tmp = tempfile.mkdtemp(dir=str(root / 'probes'), prefix='run-')
try:
    project = Path(tmp) / 'project'; home = Path(tmp) / 'home'
    project.mkdir(); home.mkdir()
    shutil.copytree(root / 'runtime', project / 'runtime')
    (project / 'lib.roc').write_text(LIB)
    subprocess.run(['roc', 'build', 'lib.roc', '--output=@lib'], cwd=project, check=True, stdout=subprocess.DEVNULL)
    (project / 'lib.roc').unlink()
    (project / 'words').write_text('alpha\n')
    (project / 'arg').write_text('argument file\n')
    def lock(body, label):
        (project / 'plan.roc').write_text(HEADER.replace('BODY', '\n'.join('    ' + l for l in body)))
        r = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-s', '200', '-o', str(Path(tmp) / 'trace'), str(root / '.six/six'), 'lock'], cwd=project, env={**os.environ, 'HOME': str(home)}, capture_output=True, text=True, timeout=300)
        ran = [l.split('"--ro-bind", ')[1].split(',')[0] for l in (Path(tmp) / 'trace').read_text().splitlines() if 'execve("/usr/bin/bwrap"' in l and '"/app"' in l and 'compiled-plan' not in l]
        errors = [l for l in r.stderr.strip().splitlines() if l.startswith('six:')]
        print(f'{label}\n   rc={r.returncode} errors={errors[:2]} library programs launched: {ran}', flush=True)
    lock(['_ = Build.source!("words")', 'Build.scan!("dep", Build.produced("lib", "source"), "arg", [])'], 'scan!(produced("lib","source"), "arg", []) with project files "@lib" and "arg"')
    lock(['_ = Build.source!("words")', 'Build.scan!("dep", "@lib", "arg", [])'], 'control: scan!("@lib", "arg", [])')
finally:
    subprocess.run(['rm', '-rf', tmp])
