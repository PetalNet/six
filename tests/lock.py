"""Resolve both architectures from a consumer and keep branch pins until update."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp)
    library = project / 'dependency'
    library.mkdir()
    platform = 'runtime/main.roc'
    shutil.copytree(root / 'runtime', project / 'runtime')
    (library / 'plan.roc').write_text('''app [run!] { pf: platform "missing.roc", dev: "https://invalid.invalid/dev/main" }
import dev.Missing
''')
    (library / 'six.lock').write_text('invalid dependency lock')
    (library / 'package.roc').write_text(f'package [Tools] {{ pf: platform "../{platform}", roc: "0.1.0" }}\n')
    (library / 'Tools.roc').write_text('''import pf.Build
Tools := [].{
    source! : Str => {}
    source! = |arch| {
        if arch == "x86_64" {
            Build.github!("src", "oriansj/bootstrap-seeds", "master")
        } else {
            Build.github!("src", "oriansj/stage0-posix-x86", "3b9c2bb6d4155e4f2e5f642b5e0f59255dfc5934")
        }
    }
}
''')
    (project / 'plan.roc').write_text('''app [run!] { pf: platform "PLATFORM", tools: "./dependency/package.roc", roc: "0.1.0" }
import tools.Tools
import pf.Build
run! : Str => I32
run! = |arch| {
    Tools.source!(arch)
    Build.finish!({})
}
'''.replace('PLATFORM', platform))
    (project / 'plan').write_bytes(b'stale executable')

    def run(command, error=None):
        result = subprocess.run([root / '.six/six', command], cwd=project,
                                env={**os.environ, 'HOME': tmp}, capture_output=True, text=True, timeout=120)
        assert result.returncode == (1 if error else 0), result.stderr
        if error:
            assert error in result.stderr, result.stderr
        return result.stderr

    lock = project / 'six.lock'
    run('build', 'RunSixLock')
    run('lock')
    current = lock.read_text()
    version, x64, arm = current.splitlines()
    assert version == 'six 1' and x64.startswith('oriansj/bootstrap-seeds\tmaster\t')
    assert arm.endswith('\t561b40bfe81dde93fdbe5d2141108805f3fbcbbff11bcfd30a685da4a7a43e44')
    old = 'oriansj/bootstrap-seeds\tmaster\t779e0105b6ea7a8f6d860cdcd7853ec33481fa5b\t5c0b88037a78beecc29293bfdf9a3e37d29ab4ab33a5b4f5771f0ab802257a81'
    assert old != x64
    earlier = current.replace(x64, old)
    lock.write_text(earlier)
    run('lock')
    run('build')
    assert lock.read_text() == earlier
    assert 'unchanged' in run('build')
    run('update')
    assert lock.read_text() == current
    assert 'unchanged' not in run('build')
    module = library / 'Tools.roc'
    source = module.read_text()
    module.write_text('invalid module')
    run('build', 'PlanCompilationFailed')
    module.write_text(source)
    for bad in ('', current + old + '\n', current.rstrip(), current.replace('six 1', 'six 2'),
                current.replace('561b', 'zzzz'), current.replace('3b9c', 'abcd', 1), current.replace('\n', '\r\n')):
        lock.write_text(bad)
        for cmd in ('build', 'lock', 'update'):
            run(cmd, 'InvalidLock')
            assert lock.read_bytes() == bad.encode()

    lock.write_text(f'six 1\n{old}\n')
    run('lock')
    assert lock.read_text() == earlier
    lock.write_text(f'six 1\n{arm}\n')
    run('build', 'RunSixLock')
    for repo in ('../x', 'a/b/c', r'a/b\n', r'a/b\t'):
        module.write_text(source.replace('oriansj/bootstrap-seeds', repo))
        run('lock', 'InvalidPackage')
        run('build', 'InvalidPackage')
    # A scan runs while locking, so its program cannot be the output of a step.
    module.write_text(source.replace('Build.github!("src", "oriansj/bootstrap-seeds", "master")',
                                     'Build.scan!("src", Build.produced("step", "scan"), "", ["main.c"])'))
    run('lock', 'InvalidLibrary')
    module.write_text(source.replace('master', '^99999.0.0'))
    run('lock', 'NoMatchingVersion')
    assert lock.read_text() == f'six 1\n{arm}\n'

    lock.write_text(current)
    (project / 'scan.roc').write_text(r'''app [choose] { pf: platform "runtime/library.roc", roc: "0.1.0" }
choose : Str -> Str
choose = |input| {
    if input.contains("use seeds") "oriansj/bootstrap-seeds\tmaster" else "PetalNet/six\t~0.1.0"
}
''')
    subprocess.run(['roc', 'build', 'scan.roc', '--output=scan'], cwd=project, check=True)
    module.write_text(source.replace('Build.github!("src", "oriansj/bootstrap-seeds", "master")',
                                     'Build.scan!("src", "scan", "", ["main.c"])'))
    (project / 'main.c').write_text('use seeds')
    run('lock')
    scanned = lock.read_text()
    assert 'scan\t' in scanned and x64 in scanned
    (project / 'scan').chmod(0o644)
    run('lock')
    assert lock.read_text() == scanned
    assert '0 choices' in run('build')
    (project / 'main.c').write_text('use six')
    run('build', 'RunSixLock')
    assert lock.read_text() == scanned
    (project / 'scan').chmod(0o755)
    run('lock')
    assert 'PetalNet/six\t~0.1.0\t' in lock.read_text() and x64 not in lock.read_text()

    # Keep the native record for CI, but never use a partial lock for builds.
    target, foreign = ('arm64musl', 'aarch64') if os.uname().machine == 'x86_64' else ('x64musl', 'x86_64')
    assert (project / 'runtime/targets' / target / 'libhost.a').exists(), 'run `bash build.sh bundle` first to build both hosts'
    subprocess.run(['roc', 'build', 'scan.roc', f'--target={target}', '--output=foreign'], cwd=project, check=True)
    module.write_text(source.replace('if arch == "x86_64"', f'if arch != "{foreign}"')
                      .replace('Build.github!("src", "oriansj/bootstrap-seeds", "master")',
                               'Build.scan!("src", "scan", "", ["main.c"])')
                      .replace('Build.github!("src", "oriansj/stage0-posix-x86", "3b9c2bb6d4155e4f2e5f642b5e0f59255dfc5934")',
                               'Build.scan!("src", "foreign", "", ["main.c"])'))
    run('lock', f'run six lock on {foreign}')
    partial = lock.read_text()
    assert '\npending\t' in partial and '\nscan\t' in partial
    run('build', f'run six lock on {foreign}')
    run('update', 'IncompleteLock')
    assert lock.read_text() == partial
    # Simulate receipt of a peer's lock with only our scan pending.
    completed = partial.replace(f'\t{foreign}\tscan', '\tPetalNet/six\t~0.1.0').replace('pending\t', 'scan\t')
    local = next(line for line in partial.splitlines() if line.startswith('scan\t'))
    digest = local.split('\t')[1]
    # An older pin shows that completing the scan resolves nothing again.
    pin = next(line for line in completed.splitlines() if line.startswith('PetalNet/six\t'))
    completed = completed.replace(pin, 'PetalNet/six\t~0.1.0\t27c862d6f3e15cc0ca2d27994b1c40ded65165ce\t' + 'a' * 64)
    lock.write_text(completed.replace(local, f'pending\t{digest}\t{os.uname().machine}\tscan'))
    run('lock')
    assert lock.read_text() == completed
