"""Exercise the installed executor against isolated workspaces and empty stores."""

import hashlib
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent
SIX = ROOT / '.out/six'


class Six(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=ROOT / '.out')
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.out = self.work / '.out'
        self.out.mkdir()
        for name in ('toolchains', 'roc', 'zig', 'six'):
            (self.out / name).symlink_to(ROOT / '.out' / name)
        for name in ('bootstrap.sha256', 'link.sha256'):
            shutil.copy(ROOT / '.out' / name, self.out)
        for name in ('platform', 'demo', 'generator'):
            shutil.copytree(ROOT / name, self.work / name, ignore=shutil.ignore_patterns('target'))
        for source in [*ROOT.glob('*.zig'), *ROOT.glob('*.lock'), *ROOT.glob('*.sh'), ROOT / 'plan.roc']:
            shutil.copy(source, self.work)
        self.plan = self.work / 'plan.roc'
        self.sock = self.out / 'executor.sock'

    def cli(self, *args, code=0):
        result = subprocess.run([SIX, *args], cwd=self.work, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=180)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout

    def serve(self):
        server = subprocess.Popen([SIX, 'serve'], cwd=self.work, umask=0)

        def cleanup():
            if server.poll() is None:
                server.kill()
            server.wait(timeout=5)

        self.addCleanup(cleanup)
        for _ in range(200):
            if self.sock.exists() and self.sock.stat().st_mode & 0o777 == 0o600:
                if subprocess.run([SIX, 'status'], cwd=self.work, capture_output=True,
                                  timeout=5).returncode == 0:
                    return server
            time.sleep(0.01)
        self.fail('server did not start with owner-only permissions')

    def test_self_build(self):
        # Start with just the source and the pinned toolchain trees. run.sh
        # builds stage one in a disposable workspace, then stage two here.
        shutil.rmtree(self.work / 'platform/targets')
        for path in self.out.iterdir():
            if path.name != 'toolchains':
                path.unlink()
        subprocess.run(['bash', 'run.sh', 'self'], cwd=self.work, check=True, timeout=300)
        lines = (self.out / 'stage1.sha256').read_text().splitlines()
        self.assertEqual(len(lines), 5)
        for line in lines:
            digest, name = line.split()
            artifact, = self.out.glob(f'store/*/{name}')
            self.assertEqual(hashlib.sha256(artifact.read_bytes()).hexdigest(), digest, name)
        warm = subprocess.check_output([self.out / 'six', 'build', 'self'], cwd=self.work, timeout=30)
        self.assertEqual(warm.count(b'cache hit //six:'), 5)

    def test_incomplete_install(self):
        (self.work / 'platform/targets/x64v1musl/rcrt1.o').write_bytes(b'incomplete')
        self.assertIn('IncompleteInstall', self.cli('build', code=1))
        self.assertFalse((self.out / 'six-configure').exists())

    def test_artifact_bytes(self):
        self.serve()
        self.assertEqual(self.cli('build').count('building //app:'), 2)
        source = self.work / 'demo/src/message.txt'
        source.write_text('changed bytes\n')
        log = self.cli('build')
        self.assertEqual(log.count('building //app:'), 2, log)
        binary = self.work / log.split('artifact //app:server/six-demo: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary]), b'CHANGED BYTES\n')
        source.write_text('CHANGED bytes\n')
        log = self.cli('build')
        self.assertIn('building //app:generate', log)
        self.assertIn('cache hit //app:server', log)

    def test_plan_replacement_and_recovery(self):
        server = self.serve()
        original = self.plan.read_text()
        self.cli('build')
        self.plan.write_text(original.replace('env: [', 'env: [{ name: "FLAVOR", value: "test" }, ', 1))
        log = subprocess.check_output(['bash', 'run.sh'], cwd=self.work, text=True, timeout=30)
        self.assertIn(f'executor pid {server.pid}: building generation 2', log)
        self.assertIn('cache hit //app:generate', log)
        self.assertIn('building //app:server', log)
        for invalid, reason in [(original.replace('\n\tgenerate,\n', '\n'), 'UnknownDependency'),
                                (original + '\nbroken = 1 + "x"\n', 'ConfigureFailed')]:
            self.plan.write_text(invalid)
            self.assertIn(reason, self.cli('build', code=1))
            self.assertIn(f'executor pid {server.pid}: generation 2,', self.cli('status'))
        self.plan.write_text(original)
        self.assertEqual(self.cli('build').count('cache hit //app:'), 2)
        self.assertIn('undeclared input was unavailable', self.cli('build', 'probe', code=1))
        self.assertIn('cache hit //app:server', self.cli('build'))
        server.kill()
        server.wait(timeout=5)
        self.assertEqual(self.cli('build').count('cache hit //app:'), 2)
        restarted = self.serve()
        self.assertIn(f'executor pid {restarted.pid}: building generation 1', self.cli('build'))
        self.cli('stop')
        self.assertEqual(restarted.wait(timeout=5), 0)
        self.assertFalse(self.sock.exists())

    def test_failed_collection_publishes_nothing(self):
        original = self.plan.read_text()
        self.plan.write_text(original.replace('outputs: [Build.output("message", "message.txt")',
            'outputs: [Build.output("message", "message.txt"), Build.output("missing", "absent")'))
        self.assertIn('FileNotFound', self.cli('build', 'internal', code=1))
        self.assertEqual(list((self.out / 'store').iterdir()), [])
        pending = self.out / 'store/.pending'
        pending.mkdir()
        (pending / 'partial').touch()
        self.plan.write_text(original)
        self.cli('build', 'internal')
        entry, = (self.out / 'store').iterdir()
        self.assertEqual({p.name for p in entry.iterdir()}, {'.complete', 'message'})

    def test_stalled_and_incompatible_clients(self):
        self.serve()
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(6)
            client.connect(str(self.sock))
            client.sendall(b'SX')
            self.assertEqual(client.recv(1), b'')
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(6)
            client.connect(str(self.sock))
            client.sendall(b'SXR9')
            self.assertIn(b'unsupported protocol version', client.makefile('rb').read())
        self.assertIn('generation 0,', self.cli('status'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
