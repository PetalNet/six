"""review8 probe harness: a small project with a directory source, built with the copy's .six/six."""
import json, os, shutil, subprocess, sys, tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
HEADER = '''app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    tool = Build.input("source:t", "source", "/opt/tool/t")
    _ = Build.source!("t")
BODY
    Build.finish!({})
}
'''
LIST = ['_ = Build.source!("package")',
        'Build.action!("list", ["/opt/tool/t", "ls", "/opt/package"], [tool, Build.input("source:package", "source", "/opt/package")], '
        '{ root: Work, env: [], result: Stdout, output: "listing" })']

class Project:
    def __init__(self, tmp, name='project'):
        self.tmp = Path(tmp)
        self.dir = self.tmp / name
        self.home = self.tmp / (name + '-home')
        self.dir.mkdir()
        self.home.mkdir()
        shutil.copytree(root / 'runtime', self.dir / 'runtime')
        tool = root / 'probes/t'
        if not tool.exists():
            subprocess.run(['cc', '-static', '-O1', str(root / 'probes/tool.c'), '-o', str(tool)], check=True)
        shutil.copy(tool, self.dir / 't')

    def build(self, body=LIST, env=None, timeout=300, pre=None, trace=True):
        text = HEADER.replace('BODY', '\n'.join('    ' + line for line in body))
        plan = self.dir / 'plan.roc'
        if not plan.exists() or plan.read_text() != text:
            plan.write_text(text)
        cmd = [str(root / '.six/six'), 'build']
        tracefile = self.tmp / 'trace'
        if trace:
            cmd = ['strace', '-qq', '-f', '-e', 'execve', '-o', str(tracefile)] + cmd
        if pre:
            cmd = ['bash', '-c', pre + ' && exec "$@"', 'x'] + cmd
        r = subprocess.run(cmd, cwd=self.dir, env={**os.environ, 'HOME': str(self.home), **(env or {})}, capture_output=True, text=True, timeout=timeout)
        runs = tracefile.read_text().count('execve("/opt/tool/t"') if trace else None
        last = [l for l in r.stderr.strip().splitlines() if l.strip()][-1:] or ['']
        return r.returncode, last[0][:200], runs, r.stderr

    def cache(self):
        c, = [d for d in self.home.glob('.cache/six-0.2/*') if len(d.name) == 64]
        return c

    def output(self, name='listing'):
        snap = json.loads((self.cache() / 'snapshot').read_text())
        paths = [f['path'] for f in snap['files'] if isinstance(f['path'], str) and f['path'].endswith('/' + name)]
        return Path(paths[-1])

    def listing(self):
        return self.output().read_text()

def local_listing(path):
    tool = root / 'probes/t'
    return subprocess.run([str(tool), 'ls', str(path)], capture_output=True, text=True, check=True).stdout

def tmpdir():
    return tempfile.TemporaryDirectory(dir=os.environ.get('R8_DIR', str(root / 'probes')), prefix='run-')
