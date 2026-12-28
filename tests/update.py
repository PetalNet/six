"""Move a plan header to a newer platform release while a package still names the old one."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    project = home / 'project'
    project.mkdir()
    packages = home / '.cache/six-0.2' / hashlib.sha256(str(project).encode()).hexdigest() / 'roc-cache/roc/packages'
    packages.mkdir(parents=True)
    env = {**os.environ, 'HOME': tmp, 'XDG_CACHE_HOME': str(packages.parents[1])}

    def bundle(source, files, release):
        out = home / f'bundle-{release}'
        out.mkdir()
        subprocess.run(['roc', 'bundle', *files, '--output-dir', out], cwd=source, env=env, check=True, stdout=subprocess.DEVNULL)
        archive, = out.glob('*.tar.zst')
        cached = packages / archive.name.removesuffix('.tar.zst')
        cached.mkdir()
        subprocess.run(['tar', 'xf', archive, '-C', cached], check=True)
        return archive.name

    files = ['main.roc', 'Build.roc', 'Kernel.roc',
             *sorted(str(p.relative_to(root / 'runtime')) for p in (root / 'runtime/targets').glob('*/*'))]
    old = 'https://github.com/PetalNet/six/releases/download/0.2.0/' + bundle(root / 'runtime', files, 'old')
    newer = home / 'newer'
    shutil.copytree(root / 'runtime', newer)
    with (newer / 'Build.roc').open('a') as build:
        build.write('\n# A later release.\n')
    new = 'https://github.com/PetalNet/six/releases/download/0.2.1/' + bundle(newer, files, 'new')
    assert old.rsplit('/', 1)[1] != new.rsplit('/', 1)[1]

    package = home / 'package'
    package.mkdir()
    (package / 'main.roc').write_text(f'package [Tools] {{ pf: platform "{old}", roc: "0.1.0" }}\n')
    (package / 'Tools.roc').write_text('''import pf.Build
Tools := [].{
    note! : Str => {}
    note! = |name| Build.task!(name, "{\\"text\\":{\\"bytes\\":\\"from the package\\"}}")
}
''')
    tools = 'https://github.com/PetalNet/sixpkgs/releases/download/0.2.0/' + bundle(package, ['main.roc', 'Tools.roc'], 'tools')

    # The release lookup is the only network request; the rest is the real worker.
    shutil.copy(root / '.six/six', home / 'six')
    worker = home / 'worker'
    worker.write_text(f'''#!/bin/sh
case "$1:$2" in
  release:PetalNet/six) printf %s "{new}";;
  release:PetalNet/sixpkgs) ;;
  *) exec "{root / '.six/worker'}" "$@";;
esac
''')
    worker.chmod(0o755)

    body = '''import pf.Build
import tools.Tools
run! : Str => I32
run! = |_| {
    Tools.note!("note")
    Build.finish!({})
}
'''

    def header(platform):
        return f'app [run!] {{ pf: platform "{platform}", tools: "{tools}", roc: "0.1.0" }}\n'

    def run(command, error=None):
        result = subprocess.run([home / 'six', command], cwd=project, env=env, capture_output=True, text=True, timeout=300)
        assert result.returncode == (1 if error else 0), result.stderr
        assert error is None or error in result.stderr, result.stderr
        return result.stderr

    plan = project / 'plan.roc'
    plan.write_text(header(old) + body)
    assert '0 choices, 1 steps' in run('build')
    run('update')
    assert plan.read_text() == header(new) + body
    assert (project / 'six.lock').read_text() == 'six 1\n'
    assert '0 choices, 1 steps' in run('build')
    run('update')
    assert plan.read_text() == header(new) + body

    broken = header(old) + body.replace('Tools.note!', 'Tools.missing!')
    plan.write_text(broken)
    run('update', 'PlanCompilationFailed')
    assert plan.read_text() == broken

    # A repository that publishes no manifest keeps its URL: the real lookup answers nothing.
    lookup = subprocess.run([root / '.six/worker', 'release', 'lukewilliamboswell/roc-platform-template-zig', 'latest'],
                            capture_output=True, timeout=60)
    assert lookup.returncode == 0 and lookup.stdout == b'', lookup.stderr
