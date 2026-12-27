"""Exercise the installed executor against isolated workspaces and empty stores."""

import base64
import concurrent.futures
import contextlib
import fcntl
import gzip
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import pty
import random
import re
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tarfile
import textwrap
import tempfile
import threading
import time
import unittest
from unittest import mock
from xml.etree import ElementTree


ROOT = Path(__file__).resolve().parent
SIX = ROOT / '.out/six'
TOOLCHAINS = Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache') / 'six/.out/toolchains'
EMULATED = Path('/proc/sys/fs/binfmt_misc/qemu-aarch64').exists()


# pnpm 12 pins its own executables in a document before the lockfile.
PNPM_12_PIN = "---\nlockfileVersion: '9.0'\n\nimporters:\n\n  .:\n    configDependencies: {}\n    packageManagerDependencies:\n      pnpm:\n        specifier: 12.30.1\n        version: 12.30.1\n\npackages:\n" + ''.join(
    f"\n  '@pnpm/exe.linux-{key}@12.30.1':\n    resolution: {{integrity: {sri}}}\n" for key, sri in {
        'arm64': 'sha512-3SiAKy6D4+Fs7jy3xNIdL1bt1Ag9DD8K5FGBhEV5ouMZXJ8XBcBEdqZrdypwoU3r58m/nd9qy9pRkaMwnapeRg==',
        'arm64-musl': 'sha512-ekXoLYK9QA8SNjtjGbO88qP5o8foZOVIM/EvgaZZ2UwEKA83Ww9HWlJ4CP7fQgJnh77KoXD6T+z7xESlzmvbaQ==',
        'x64': 'sha512-WMPwIwsKex7d1yHcJt+cbaDV3cgqG26kVf3+0D4lk0UbjdPwi2OpTh2lj7XaeC9yLvcY4ymwwDaK6P+TLrP5aQ==',
        'x64-musl': 'sha512-LscuMHK2bXLBdDZFRmuNz6oNxFXtbdCxRZ4A5r0gEkhAhRa289H0addQWcWS55QrRA/scZ4sa/iFFfxqLmjwjw==',
    }.items()) + '\n---\n'


class Six(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=ROOT / '.out')
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.out = self.work / '.out'
        self.out.mkdir()
        for name in ('roc', 'zig', 'six'):
            (self.out / name).symlink_to(ROOT / '.out' / name)
        for name in ('bootstrap.sha256', 'link.sha256'):
            shutil.copy(ROOT / '.out' / name, self.out)
        for name in ('platform', 'demo', 'generator', 'packages'):
            shutil.copytree(ROOT / name, self.work / name, ignore=shutil.ignore_patterns('target'))
        shutil.copytree(ROOT / 'examples/cargo', self.work / 'examples/cargo', ignore=shutil.ignore_patterns('target'))
        for source in [*ROOT.glob('*.zig'), *ROOT.glob('*.lock'), *ROOT.glob('*.sh'), ROOT / 'plan.roc', ROOT / 'Packages.roc']:
            shutil.copy(source, self.work)
        self.plan = self.work / 'plan.roc'
        self.sock = self.out / 'executor.sock'
        # Each test has a user cache of its own, which shares the toolchains.
        roc = os.environ.get('ROC_CACHE_DIR') or Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache') / 'roc'
        self.cache = self.work / 'cache'
        self.shared = self.user_cache(self.cache)
        # In CI, tools would not reuse what their last runs left.
        patch = mock.patch.dict(os.environ, XDG_CACHE_HOME=str(self.cache), ROC_CACHE_DIR=str(roc), CI='')
        patch.start()
        self.addCleanup(patch.stop)
        # Six reports to these, and the tests can run in GitHub Actions themselves.
        for name in ('GITHUB_ACTIONS', 'GITHUB_STEP_SUMMARY'):
            os.environ.pop(name, None)

    def user_cache(self, place):
        (place / 'six/.out').mkdir(parents=True)
        (place / 'six/.out/toolchains').symlink_to(TOOLCHAINS)
        # Two tests can want the same new toolchain at once.
        (place / 'six/.out/provision.lock').symlink_to(TOOLCHAINS.parent / 'provision.lock')
        return place / 'six'

    def reuse(self, name, plan, made, count, shared=None):
        """Builds a plan in the user's own cache, and copies what the tasks that `made`
        matches wrote to this test's cache, with the downloads that they read."""
        repo, home, shared = self.work / name, TOOLCHAINS.parents[2], shared or self.shared
        repo.mkdir(exist_ok=True)
        (repo / 'plan.roc').write_text(textwrap.dedent(plan))
        built = subprocess.run([SIX, 'build', '-v', '--no-link'], cwd=repo, env=dict(os.environ, XDG_CACHE_HOME=str(home)),
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
        self.assertEqual(built.returncode, 0, built.stdout)
        entries = {Path(path).parent.name for path in re.findall(rf'^artifact {made}/\S+: (.*)$', built.stdout, re.M)}
        self.assertEqual(len(entries), count, built.stdout)
        (shared / 'actions').mkdir(exist_ok=True)
        for entry in entries:
            if not (shared / 'store' / entry).exists():
                shutil.copytree(home / 'six/store' / entry, shared / 'store' / entry)
        for receipt in (home / 'six/actions').iterdir():
            if any(entry in receipt.read_text() for entry in entries):
                shutil.copy(receipt, shared / 'actions')
        (shared / 'sources').mkdir(exist_ok=True)
        for unpacked in re.findall(rf'^(?:fetched|cache hit) {made}: (/.*)$', built.stdout, re.M):
            for source in Path(unpacked).parent.glob(Path(unpacked).name.split('-')[0] + '*'):
                if not (shared / 'sources' / source.name).exists():
                    (shutil.copytree if source.is_dir() else shutil.copy)(source, shared / 'sources' / source.name)

    def reuse_libc(self):
        """Puts the C libraries that tests link in this test's user cache. Zig takes
        a minute for each, so the user's own cache keeps them, like toolchains."""
        flags = [['-target', target] for target in ('x86_64-linux-musl', 'aarch64-linux-musl', 'x86_64-windows-gnu')]
        every = [*flags, [*flags[0], '-lunwind']]
        tasks = ', '.join(f'link("//{i}", {json.dumps(each)})' for i, each in enumerate(every))
        self.reuse('libc', """\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Zig

            link = |name, flags| Zig.with_libc(
                Capture({ toolchain: "bootstrap.lock", argv: ["/zig", "version"], env: [{ name: "ZIG_LIB_DIR", value: "/lib" }], inputs: [], output: "version" }), flags,
            ).and_then(|action| Build.task(name, "runtime", action))

            plan : Plan
            plan = { outputs: [TASKS] }
            """.replace('TASKS', tasks), '//zig:libc.*', len(every))

    def reuse_oils(self, shared=None):
        """Puts Oils in a user cache, which the scripts of Cargo, Pnpm and Pub run
        with. A test would else download and compile it, which takes a minute."""
        self.reuse('oils', """\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Oils
            import pf.Plan

            plan : Plan
            plan = { outputs: [Oils.program] }
            """, '//(?:oils|zig:libc)[^/]*', 2, shared)

    def cli(self, *args, code=0, env=None, cwd=None, brief=False):
        verbose = args[:1] == ('build',) and not brief
        if verbose:
            args = (*args, '-v')
        result = subprocess.run([SIX, *args], cwd=cwd or self.work, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=600)
        self.assertEqual(result.returncode, code, result.stdout)
        # A verbose log has the colors that tools print.
        return re.sub(r'\x1b\[[\d;]*m', '', result.stdout) if verbose else result.stdout

    def machine(self, path):
        """What CPU an ELF program is for: 62 is x86-64, and 183 is ARM64."""
        data = (self.work / path).read_bytes()
        self.assertEqual(data[:4], b'\x7fELF')
        return int.from_bytes(data[18:20], 'little')

    def arm64(self):
        """Cross-compiles an executor that runs under qemu-user."""
        flags = ['-target', 'aarch64-linux-musl', '-O', 'ReleaseSafe', '-fstrip']
        host = self.work / 'platform/targets/arm64musl/libhost.a'
        host.parent.mkdir(exist_ok=True)
        shutil.copy(ROOT / '.out/roc_platform_abi.zig', self.out)
        for args in (['build-lib', 'host.zig', *flags, '-fPIC', '-fcompiler-rt', f'-femit-bin={host}'],
                     ['build-exe', 'executor.zig', *flags, f'-femit-bin={self.out}/six-aarch64']):
            subprocess.run([ROOT / '.out/zig', *args], cwd=self.work, check=True)
        return self.out / 'six-aarch64'

    def serve(self, cwd=None):
        server = subprocess.Popen([SIX, 'serve'], cwd=cwd or self.work, umask=0)

        def cleanup():
            if server.poll() is None:
                server.kill()
            server.wait(timeout=5)

        self.addCleanup(cleanup)
        for _ in range(200):
            if self.sock.exists() and self.sock.stat().st_mode & 0o777 == 0o600:
                if subprocess.run([SIX, 'status'], cwd=cwd or self.work, capture_output=True,
                                  timeout=5).returncode == 0:
                    return server
            time.sleep(0.01)
        self.fail('server did not start with owner-only permissions')

    def https(self, files, login=None, answer=None):
        cert, key = self.out / 'cert.pem', self.out / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                        '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
                        '-keyout', key, '-out', cert], stderr=subprocess.PIPE, check=True)
        requests = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                if answer:
                    status, payload = answer(self)
                    self.send_response(status)
                    if isinstance(payload, str):
                        self.send_header('Location', payload)
                        payload = b''
                    self.send_header('Content-Length', str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                sent = self.headers.get('Authorization')
                if self.path not in files or sent not in (None, login) or self.path.startswith('/private/') and sent != login:
                    self.send_error(404)
                    return
                payload = files[self.path]
                if callable(payload):
                    payload = payload()
                if isinstance(payload, str):
                    self.send_response(302)
                    self.send_header('Location', payload)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header('Content-Length', str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        self.addCleanup(server.server_close)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        env = dict(os.environ, CURL_CA_BUNDLE=str(cert), NO_PROXY='127.0.0.1')
        return server, env, f'https://127.0.0.1:{server.server_port}', requests

    def test_workspace_discovery(self):
        nested = self.work / 'packages/hello/src/subdir'
        nested.mkdir(parents=True)
        self.assertIn('building //app:generate', self.cli('build', 'internal', cwd=nested))
        server = self.serve(cwd=nested)
        self.assertIn(f'pid {server.pid}:', self.cli('status', cwd=self.work / 'demo'))
        self.cli('stop', cwd=nested)
        self.assertEqual(server.wait(timeout=5), 0)
        self.assertFalse(list((self.work / 'packages').rglob('.out')))
        (nested / '.git').touch()
        self.assertIn('WorkspaceNotFound', self.cli('build', cwd=nested, code=1))
        self.assertFalse((nested / '.out').exists())

    def write_packages(self, sources, name, versions, outputs='["result"]', after=''):
        """A plan that chooses a package and builds it."""
        self.plan.write_text(textwrap.dedent(f"""\
            app [plan] {{ pf: platform "platform/main.roc", roc: "0.1.0" }}

            import pf.Build
            import pf.Package
            import pf.Plan
            IMPORT
            resolved = Package.resolve({{ name: "//p", sources: [{sources}], needs: [Package.require("{name}", "{versions}")] }})

            plan : Plan
            plan = {{ outputs: [Build.target({{ name: "//built", group: "runtime", outputs: {outputs} }}, resolved.and_then(|all| Package.build(all, "{name}")){after})] }}
            """).replace('IMPORT\n', 'import Packages\n\n' if 'Packages' in sources else '\n'))

    # What another project's plan.roc says, beside a Packages.roc.
    exporting = 'app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }\n\nimport pf.Plan\nimport Packages\n\nplan : Plan\nplan = { exports: Packages.all, outputs: [] }\n'

    @staticmethod
    def archive(files, top='top/sub/'):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, text in files.items():
                info = tarfile.TarInfo(f'{top}{name}')
                info.size = len(text.encode())
                tar.addfile(info, io.BytesIO(text.encode()))
        return data.getvalue()

    def test_package_library(self):
        # The packages of this checkout, chosen and built by the Roc library.
        self.reuse_libc()
        write = self.write_packages

        def build(code=0, env=None, target=None):
            log = self.cli('build', *(['--target', target] if target else []), code=code, env=env)
            return log, re.findall(r'^building //(?!p:|built|package:)(\S+)', log, re.M)

        def result(log, name):
            return self.work / log.split(f'artifact //{name}/result: ')[1].splitlines()[0]

        write('Here(Packages.all)', 'welcome', '^1.0.0')
        log, ran = build()
        self.assertEqual(ran, ['config', 'welcome:scan', 'hello:scan', 'world', 'hello', 'welcome'])
        self.assertNotIn('compiling', log)
        self.assertEqual(subprocess.check_output([result(log, 'welcome')], text=True), 'Hello, world!\n')
        self.assertEqual(build()[1], [])
        # Another target builds the same graph, and reuses what does not depend on it.
        for target, magic, at, machine in [('x64-windows', b'MZ', None, 0x8664), ('arm64-linux', b'\x7fELF', 18, 183)]:
            log, ran = build(target=target)
            self.assertEqual(ran, ['welcome'])
            data = result(log, 'welcome').read_bytes()
            self.assertEqual(data[:len(magic)], magic)
            at = at or int.from_bytes(data[60:64], 'little') + 4
            self.assertEqual(int.from_bytes(data[at:at + 2], 'little'), machine)
        # Without one, it is this machine.
        self.assertEqual(build()[1], [])
        self.assertEqual(build(target='x64-linux')[1], [])
        self.assertIn('usage', self.cli('build', '--target', 'riscv64-linux', code=2))
        # Another build's result makes `welcome` need `goodbye` instead.
        config = self.work / 'packages/config/config.c'
        config.write_text(config.read_text().replace('ARRIVING 1', 'ARRIVING 0'))
        log, ran = build()
        self.assertEqual(ran, ['config', 'welcome:scan', 'goodbye', 'welcome'])
        self.assertEqual(subprocess.check_output([result(log, 'welcome')], text=True), 'Goodbye!\n')

        # Each of these prints its text, then what it needs.
        library = textwrap.dedent("""\
            print : Str, Str, List(Str), List(Build.Input), Package.Needed -> Build(Build.Built)
            print = |name, toolchain, files, inputs, needed| Build.task(
            	name,
            	"package",
            	Capture({
            		toolchain,
            		argv: ["/bin/cat"].concat(files).concat(needed.map(|one| "deps/${one.name}")),
            		env: [],
            		inputs: inputs.concat(needed.map(|one| Build.artifact(one.built, "result", "deps/${one.name}"))),
            		output: "result",
            	}),
            )

            read : Build.Built -> Build(List(Package.Requirement))
            read = |built| Build.read(
            	built,
            	"result",
            	|text| {
            		found : Try(List(Package.Requirement), _)
            		found = Json.parse(text)
            		found.map_err(|InvalidJson(reason)| reason)
            	},
            )
            """)

        def package(name, version, needs=(), found=None, toolchain='node.lock'):
            files = {'text': f'{name} {version}\n'}
            discover = ''
            if found is not None:
                files['found.json'] = json.dumps([{'name': n, 'version': v} for n, v in found])
                discover = f'discover: With(|_| print("//{name}@{version}:discover", "node.lock", ["found.json"], [Build.source("DIR/found.json", "found.json")], []).and_then(read)), '
            fields = ', '.join(f'{{ name: "{n}", version: "{v}" }}' for n, v in needs)
            return f'name: "{name}", version: "{version}", needs: [{fields}], {discover}build: |needed| print("//{name}@{version}", "{toolchain}", ["text"], [Build.source("DIR/text", "text")], needed)', files

        def workspace(*members, root='', head=''):
            listed = ', '.join(f'Package.new({{ {fields} }})'.replace('DIR', f'{root}m{i}') for i, (fields, _) in enumerate(members))
            return {'plan.roc': self.exporting,
                    'Packages.roc': f'{head}import pf.Build\nimport pf.Package\n\nPackages := [].{{\n\tall : List(Package)\n\tall = [{listed}]\n}}\n\n{library}'} | {
                f'm{i}/{f}': text for i, (_, files) in enumerate(members) for f, text in files.items()}

        # Another project at two revisions. Its names are its own: this checkout
        # has a `hello` too.
        archive = self.archive
        old = [package('hello', '1.0.0', [('world', '^0.2.0')]), package('world', '0.2.1')]
        files = {
            '/old': archive(workspace(*old)),
            '/new': archive(workspace(old[0], package('world', '0.2.2'), package('world', '0.3.0'))),
            '/next': archive(workspace(old[0], package('world', '0.2.2'), package('world', '1.0.0'), package('other', '1.0.0'))),
            '/evil': archive(workspace(package('hello', '1.0.0', toolchain='evil.lock'))),
            '/found': archive(workspace(package('hello', '1.0.0', found=[('world', '^0.2.0')]), package('world', '0.2.1'))),
        }
        _, env, origin, _ = self.https(files)
        digest = hashlib.sha256(b'listed').hexdigest()
        # Plans can use modules beside them, and packages of downloads alone.
        fetched = f'Build.fetch({{ name: "//file", group: "package", url: "{origin}/file", digest: Sha256(Digests.file), unpack: File }}).and_then(|file| print("//listed@1.0.0", "node.lock", ["text"], [Build.artifact(file, "source", "text")], needed).from(["{origin}/file"]))'
        listed = workspace((f'name: "listed", version: "1.0.0", build: |needed| {fetched}', {}), head='import Digests\n')
        files |= {'/file': b'listed', '/listed': archive(listed | {'Digests.roc': f'Digests := [].{{ file = "{digest}" }}\n'})}
        # Roc can import any file that it sees, so another project's sees none of ours.
        secret = self.work / 'secret.txt'
        secret.write_text('host secret')
        files['/thief'] = archive({'plan.roc': self.exporting, 'Packages.roc': f'import "{"../" * 20}{str(secret)[1:]}" as stolen : Str\n\nPackages := [].{{ all = |_| crash stolen }}\n'})
        source = lambda path: f'Project({{ namespace: "acme/tools", url: "{origin}{path}", directory: "sub" }})'

        def use(path, name='hello', code=0, versions='^1.0.0', **options):
            write(source(path), f'acme/tools/{name}', versions, **options)
            locked = self.cli('lock', env=env, code=code)
            return locked if code else self.cli('build', env=env)

        for sources, world in [([source('/old')], '0.2.1'), ([source('/old'), source('/new')], '0.2.2')]:
            write(', '.join(['Here(Packages.all)', *sources]), 'acme/tools/hello', '^1.0.0')
            if world == '0.2.1':
                self.assertIn('six.lock has no hash for it; run `six lock`', self.cli('build', code=1, env=env))
            self.cli('lock', env=env)
            log, _ = build(env=env)
            self.assertEqual(result(log, 'hello@1.0.0').read_text(), f'hello 1.0.0\nworld {world}\n')
        # A new archive reruns nothing if the package's own files are the same.
        write(', '.join(['Here(Packages.all)', source('/old'), source('/next')]), 'acme/tools/hello', '^1.0.0')
        self.assertIn('/next in six.lock', self.cli('lock', env=env))
        self.assertEqual(build(env=env)[1], [])
        # Six names another project's packages before it compiles them, and only then.
        told = lambda **options: re.findall(r'^  compiling (.*)$', self.cli('build', env=env, **options), re.M)
        self.assertEqual(told(brief=True), [])
        shutil.rmtree(self.shared / 'actions')
        both = [f'p:acme/tools/{id} from {origin}/{path}' for id, path in [('world@0.2.2', 'next'), ('hello@1.0.0', 'old')]]
        self.assertEqual(told(brief=True), both)
        shutil.rmtree(self.shared / 'actions')
        self.assertEqual(told(), both)
        # GitHub's archives go by the repository's name. This one is already cached.
        github = 'https://codeload.github.com/acme/tools/tar.gz/0123456789abcdef0123456789abcdef01234567'
        digest = hashlib.sha256(files['/old']).hexdigest()
        (self.shared / 'sources' / digest).write_bytes(files['/old'])
        (self.work / 'six.lock').write_text(f'{digest} {github}\n')
        write(f'Project({{ namespace: "acme/tools", url: "{github}", directory: "sub" }})', 'acme/tools/world', '^0.2.0')
        self.assertEqual(told(brief=True), ['p:acme/tools/world@0.2.1 from github.com/acme/tools'])
        # What another project's package discovers is its own too.
        self.assertEqual(result(use('/found'), 'hello@1.0.0').read_text(), 'hello 1.0.0\nworld 0.2.1\n')
        self.assertIn('its toolchain must be one that Six carries, not evil.lock', use('/evil', code=1))
        log = use('/thief', code=1)
        self.assertIn('secret.txt', log)
        self.assertNotIn('host secret', log)
        self.assertEqual(result(use('/listed', 'listed'), 'listed@1.0.0').read_text(), 'listed')
        # Its plan is one project's, and what it compiles is another's.
        shutil.rmtree(self.shared / 'actions')
        self.assertEqual(told(), [f'p:acme/tools/listed@1.0.0 from {origin}/listed, {origin}/file'])

        def local(*members):
            shutil.rmtree(self.work / 'local', ignore_errors=True)
            for name, text in workspace(*members, root='local/').items():
                if name == 'plan.roc':
                    continue
                path = self.work / name if name == 'Packages.roc' else self.work / 'local' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)

        # A package of one's own can compile somebody else's code too.
        files |= {'/one': b'1', '/two': b'2'}
        fetch = lambda path: f'Build.fetch({{ name: "//{path}", group: "package", url: "{origin}/{path}", digest: Sha256("{hashlib.sha256(files["/" + path]).hexdigest()}"), unpack: File }})'
        local((f'name: "wrapped", version: "1.0.0", build: |needed| Build.all([{fetch("one")}, {fetch("two")}]).and_then(|_| print("//wrapped", "node.lock", ["one", "two"], [Build.artifact({{ producer: "//one" }}, "source", "one"), Build.artifact({{ producer: "//two" }}, "source", "two")], needed).from(["{origin}/one", "{origin}/two"]))', {}))
        write('Here(Packages.all)', 'wrapped', '1.0.0', after=f'.with_origins(["{origin}"])')
        self.assertEqual(told(), [f'wrapped from {origin}/one, {origin}/two'])
        shutil.rmtree(self.shared / 'actions')
        events = [json.loads(line) for line in self.cli('build', '--json', env=env, brief=True).splitlines()]
        wrapped, = (e['id'] for e in events if e.get('name') == '//wrapped')
        self.assertEqual([e.get('text') for e in events if e['event'] == 'notice' or e['event'] == 'started' and e['id'] == wrapped],
                         [f'  compiling wrapped from {origin}/one, {origin}/two\n', None])

        # What `b` finds rules out the newest `c`, which `a` alone would take.
        write('Here(Packages.all)', 'a', '1.0.0')
        c = [package('c', version) for version in ('1.0.0', '1.1.0')]
        local(package('a', '1.0.0', [('b', '^1.0.0'), ('c', '^1.0.0')]), package('b', '1.0.0', found=[('c', '1.0.0')]), *c)
        log, ran = build()
        self.assertEqual((ran, result(log, 'a@1.0.0').read_text()), (['b@1.0.0:discover', 'c@1.0.0', 'b@1.0.0', 'a@1.0.0'], 'a 1.0.0\nb 1.0.0\nc 1.0.0\nc 1.0.0\n'))
        local(package('a', '1.0.0', [('b', '^1.0.0'), ('c', '1.1.0')]), package('b', '1.0.0', found=[('c', '1.0.0')]), *c)
        self.assertIn("Because a needs c 1.1.0, a cannot be used.", build(1)[0])
        local(package('a', '1.0.0', [('b', '^1.0.0')]), package('b', '1.0.0', found=[('a', '1.0.0')]))
        self.assertIn('packages need each other: a -> b -> a', build(1)[0])

    def test_use_package(self):
        # All that a plan says about a package of another repository.
        show = lambda name, version, output, text: f'Package.new({{ name: "{name}", version: "{version}", outputs: ["{output}"], build: |_| Build.task("//{name}@{version}", "package", Capture({{ toolchain: "node.lock", argv: ["/bin/cat", "text"], env: [], inputs: [Build.text("{text}", "text")], output: "{output}" }})) }})'
        shown = ', '.join([show('hello', '1.9.0', 'greeting', 'old'), show('hello', '1.10.0', 'greeting', 'new'), show('other', '1.0.0', 'result', 'other')])
        packages = f'import pf.Build\nimport pf.Package\n\nPackages := [].{{\n\tall : List(Package)\n\tall = [{shown}]\n}}\n'
        archive = self.archive({'plan.roc': self.exporting, 'Packages.roc': packages}, top='top/')
        _, env, origin, _ = self.https({'/tools': archive})
        head = 'app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }\n\nimport pf.Build\nimport pf.Package\nimport pf.Plan\n\n'

        def write(outputs, source=f'Archive("acme/tools", "{origin}/tools")', more=''):
            self.plan.write_text(f'{head}hello = Package.use({{ from: {source}, name: "hello"{more} }})\n\nother = Package.use({{ from: {source}, name: "other" }})\n\nplan : Plan\nplan = {{ outputs: [{outputs}] }}\n')

        result = self.work / 'result'
        write('hello, other')
        self.assertIn('run `six lock`', self.cli('build', env=env, code=1))
        self.assertIn('run `six lock hello`', self.cli('build', 'hello', env=env, code=1))
        self.cli('lock', env=env)
        self.assertEqual((self.work / 'six.lock').read_text(), f'{hashlib.sha256(archive).hexdigest()} {origin}/tools\n')
        # With no group `runtime`, that is every output, and each has its own too.
        self.cli('build', env=env)
        self.assertEqual({path.name: path.read_text() for path in result.iterdir()}, {'greeting': 'new', 'result': 'other'})
        self.cli('build', 'hello', env=env)
        self.assertEqual({path.name for path in result.iterdir()}, {'greeting'})
        write('hello', more=', version: "1.9.0"')
        self.cli('build', env=env)
        self.assertEqual((result / 'greeting').read_text(), 'old')

        # Other builds use what the package supplies, without listing it.
        copy = lambda output: f'hello.and_then(|built| Build.task("//copy", "runtime", Capture({{ toolchain: "node.lock", argv: ["/bin/cat", "in"], env: [], inputs: [Build.artifact(built, "{output}", "in")], output: "copy" }})))'
        write(copy('greeting'))
        self.cli('build', env=env)
        self.assertEqual((result / 'copy').read_text(), 'new')
        write(copy('nothing'))
        self.assertIn('//acme/tools/hello supplies no output nothing, which //copy needs', self.cli('build', env=env, code=1))

        # GitHub's archives need only a commit. This one is already cached.
        commit = '0123456789abcdef0123456789abcdef01234567'
        (self.work / 'six.lock').write_text(f'{hashlib.sha256(archive).hexdigest()} https://codeload.github.com/acme/tools/tar.gz/{commit}\n')
        write('hello', f'GitHub("acme/tools", "{commit}")')
        self.cli('build', env=env)
        self.assertEqual((result / 'greeting').read_text(), 'new')

    def test_other_projects(self):
        self.reuse_oils()
        # Another project's packages are builds like any other, which read its
        # files and never the user's.
        files = {}
        _, env, origin, _ = self.https(files)
        crates = {str(path.relative_to(ROOT / 'examples')): path.read_text() for path in (ROOT / 'examples/cargo').rglob('*') if path.is_file() and 'target' not in path.parts}
        head = 'import pf.Build\nimport pf.Cargo\nimport pf.Package\nimport pf.Pnpm\n\nPackages := [].{\n\tall : List(Package)\n\tall = ['
        task = lambda toolchain, inputs, argv='["/bin/cat", "text"]': f'Build.task("//stolen", "package", Capture({{ toolchain: "{toolchain}", argv: {argv}, env: [], inputs: [{inputs}], output: "result" }}))'

        def project(path, *packages, extra=None):
            files[path] = self.archive({'plan.roc': self.exporting, 'Packages.roc': head + ', '.join(f'Package.new({{ {fields} }})' for fields in packages) + ']\n}\n'} | (extra or {}))

        graph = 'Cargo.unit_graph({ name: "//cargo:app", root: "cargo", sources: [], member: "app", binary: "app", features: [] }).and_then(|graph| Cargo.compile(graph.root))'
        project('/crates', f'name: "app", version: "1.0.0", outputs: ["app"], build: |_| {graph}', extra=crates)
        reads = lambda path: f'name: "app", version: "1.0.0", build: |_| {task("node.lock", f"""Build.source("{path}", "text")""")}'
        project('/ours', reads('secret.txt'))
        project('/up', reads('../secret.txt'))
        project('/out', reads('.out/six'))
        project('/named', f'name: "app", version: "1.0.0", build: |_| {task("node.lock", """Build.artifact({ producer: "//private" }, "result", "text")""")}')
        project('/lock', f'name: "app", version: "1.0.0", build: |_| {task("theirs.lock", """Build.text("x", "text")""")}')
        project('/unpinned', 'name: "app", version: "1.0.0", build: |_| Build.fetch({ name: "//file", group: "package", url: "https://static.crates.io/x", digest: Locked, unpack: File })')
        project('/elsewhere', f'name: "app", version: "1.0.0", build: |_| Build.fetch({{ name: "//file", group: "package", url: "https://example.com/x", digest: Sha256("{"0" * 64}"), unpack: File }})')
        # This one takes its package from a third project.
        nested = f'name: "app", version: "1.0.0", outputs: ["app"], build: |_| Package.resolve({{ name: "//q", sources: [Project({{ namespace: "deep", url: "{origin}/crates", directory: "sub" }})], needs: [Package.require("deep/app", "1.0.0")] }}).and_then(|chosen| Package.build(chosen, "deep/app"))'
        project('/nested', nested, extra={'six.lock': f'{hashlib.sha256(files["/crates"]).hexdigest()} {origin}/crates\n'})
        (self.work / 'secret.txt').write_text('host secret')
        shutil.copy(ROOT / 'node.lock', self.work / 'theirs.lock')

        def use(path, code=0, outputs='["result"]', after=''):
            self.write_packages(f'Project({{ namespace: "acme", url: "{origin}{path}", directory: "sub" }})', 'acme/app', '1.0.0', outputs=outputs, after=after)
            text = self.plan.read_text()
            private = 'Build.task("//private", "runtime", Capture({ toolchain: "node.lock", argv: ["/bin/cat", "text"], env: [], inputs: [Build.source("secret.txt", "text")], output: "result" })), '
            self.plan.write_text(text.replace('outputs: [Build.target', f'outputs: [{private}Build.target'))
            log = self.cli('lock', env=env, code=code)
            return log if code else self.cli('build', env=env)

        run = lambda log: subprocess.check_output([self.work / log.split('artifact //cargo:app@0.1.0/app/app: ')[1].splitlines()[0]], text=True)
        # The user's own crate of that name says something else.
        ours = self.work / 'cargo'
        shutil.copytree(self.work / 'examples/cargo', ours)
        formal = ours / 'formal/src/lib.rs'
        formal.write_text(formal.read_text().replace('Good evening', 'Wrong'))
        self.assertEqual(run(use('/crates', outputs='["app"]')), 'Good evening, Six! (3 letters)\n')
        # The same sources give the same actions, whoever wrote the plan.
        log = use('/nested', outputs='["app"]')
        self.assertEqual(run(log), 'Good evening, Six! (3 letters)\n')
        self.assertNotIn('building //cargo:', log)
        self.assertNotIn('compiling', log)
        shutil.rmtree(self.shared / 'actions')
        self.reuse_oils()
        told = re.findall('^  compiling (.*)$', self.cli('build', env=env), re.M)
        self.assertEqual(told, [f'p:acme/app@1.0.0 from {origin}/nested', f'q:deep/app@1.0.0 from {origin}/crates'])
        # pnpm installs the project's workspace and runs its scripts.
        pnpm = {str(path.relative_to(ROOT / 'examples')): path.read_text() for path in (ROOT / 'examples/pnpm').rglob('*') if path.is_file() and not {'node_modules', 'dist'} & set(path.parts)}
        installed = 'Pnpm.install({ name: "//pnpm", group: "pnpm", root: "pnpm", node: Build.ready("node.lock"), config: ["pnpm-workspace.yaml"], sources: [], scripts: ["build"], outputs: ["dist"], env: [] })'
        project('/pnpm', f'name: "app", version: "1.0.0", outputs: ["log"], build: |_| {installed}.and_then(|workspace| Pnpm.run(workspace, {{ name: "//pnpm:start", group: "pnpm", member: ".", args: ["--silent", "start"], modules: Shared, sources: [], inputs: [], outputs: [] }}))', extra=pnpm)
        log = use('/pnpm', outputs='["log"]')
        self.assertIn('Hello, pnpm!', (self.work / log.split('artifact //pnpm:start/log: ')[1].splitlines()[0]).read_text())
        for path, reason in [('/ours', 'cannot read input'), ('/up', 'InvalidPath'), ('/out', 'cannot read input'), ('/named', '//stolen needs unknown task //private'),
                             ('/lock', 'its toolchain must be one that Six carries, not theirs.lock'), ('/unpinned', 'which only that project can add'),
                             ('/elsewhere', 'fetches from an undeclared origin: https://example.com/x')]:
            with self.subTest(path):
                log = use(path, code=1)
                self.assertIn(reason, log)
                self.assertNotIn('building //stolen', log)
        self.assertNotIn('static.crates.io', (self.work / 'six.lock').read_text())

    def authority(self):
        """Stands in for sigstore: an executor that trusts its keys, and what signs attestations."""
        home = self.work / 'authority'
        home.mkdir()

        def openssl(*args, data=None):
            return subprocess.run(['openssl', *args], cwd=home, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout

        b64 = lambda data: base64.b64encode(data).decode()
        sha256 = lambda data: hashlib.sha256(data).hexdigest()
        for name, curve in [('ca', 'P-384'), ('log', 'P-256'), ('leaf', 'P-256')]:
            openssl('genpkey', '-algorithm', 'EC', '-pkeyopt', f'ec_paramgen_curve:{curve}', '-out', f'{name}.key')
        openssl('req', '-x509', '-new', '-key', 'ca.key', '-sha384', '-days', '2', '-subj', '/O=test/CN=authority', '-outform', 'DER', '-out', 'ca.der')
        openssl('x509', '-inform', 'DER', '-in', 'ca.der', '-out', 'ca.pem')
        openssl('req', '-new', '-key', 'leaf.key', '-subj', '/CN=leaf', '-out', 'leaf.csr')
        log_key = openssl('pkey', '-in', 'log.key', '-pubout', '-outform', 'DER')
        (self.work / 'sigstore_roots.zig').write_text(f'pub const fulcio = "{b64((home / "ca.der").read_bytes())}";\npub const rekor = "{b64(log_key)}";\n')
        six = self.out / 'six-test'
        subprocess.run([ROOT / '.out/zig', 'build-exe', 'executor.zig', '-target', 'x86_64-linux-musl', '-mcpu=baseline', '-O', 'ReleaseSafe', '-fstrip', f'-femit-bin={six}'], cwd=self.work, check=True)
        patch = mock.patch.dict(globals(), SIX=six)
        patch.start()
        self.addCleanup(patch.stop)

        def attest(digest, id='7', repository='acme/tools', ref='refs/heads/main', workflow='acme/six/.github/workflows/publish.yml', commit='', runner='github-hosted', late=0):
            claims = {8: 'https://token.actions.githubusercontent.com', 9: f'https://github.com/{workflow}@refs/heads/main', 11: runner, 12: f'https://github.com/{repository}', 13: commit, 14: ref, 15: id}
            (home / 'leaf.ext').write_text(''.join(f'1.3.6.1.4.1.57264.1.{n} = ASN1:UTF8String:{text}\n' for n, text in claims.items()))
            pem = openssl('x509', '-req', '-in', 'leaf.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-sha384', '-days', '1', '-extfile', 'leaf.ext')
            statement = json.dumps({'_type': 'https://in-toto.io/Statement/v1', 'predicateType': 'https://slsa.dev/provenance/v1', 'subject': [{'name': 'x', 'digest': {'sha256': digest}}], 'predicate': {}}).encode()
            kind = 'application/vnd.in-toto+json'
            signature = b64(openssl('dgst', '-sha256', '-sign', 'leaf.key', data=f'DSSEv1 {len(kind)} {kind} {len(statement)} '.encode() + statement))
            body = b64(json.dumps({'apiVersion': '0.0.1', 'kind': 'dsse', 'spec': {'payloadHash': {'algorithm': 'sha256', 'value': sha256(statement)}, 'signatures': [{'signature': signature, 'verifier': b64(pem)}]}}).encode())
            when = int(time.time()) + late
            entry = f'{{"body":"{body}","integratedTime":{when},"logID":"{sha256(log_key)}","logIndex":5}}'
            return json.dumps({
                'mediaType': 'application/vnd.dev.sigstore.bundle.v0.3+json',
                'verificationMaterial': {
                    'certificate': {'rawBytes': b64(openssl('x509', '-outform', 'DER', data=pem))},
                    'tlogEntries': [{'logIndex': '5', 'integratedTime': str(when), 'inclusionPromise': {'signedEntryTimestamp': b64(openssl('dgst', '-sha256', '-sign', 'log.key', data=entry.encode()))}, 'canonicalizedBody': body}],
                },
                'dsseEnvelope': {'payload': b64(statement), 'payloadType': kind, 'signatures': [{'sig': signature}]},
            }).encode()

        return attest

    def test_prebuilt_results(self):
        self.share_results()
        attest = self.authority()
        platform = 'linux-x86_64'
        # A registry like GHCR: it wants a token, and sends blobs from another host,
        # which must not see the token.
        registry, token = {}, 'dG9rZW4='

        def answer(handler):
            path, sent = handler.path, handler.headers.get('Authorization')
            if path.startswith('/token?'):
                return 200, json.dumps({'token': token}).encode() if path.endswith('scope=repository:acme/tools/six:pull') else b'{}'
            if path.startswith('/storage/'):
                return (400, b'') if sent else (200, registry[path.removeprefix('/storage/')])
            if sent != f'Bearer {token}':
                return 401, b''
            kind, _, name = path.removeprefix('/v2/acme/tools/six/').partition('/')
            if name not in registry:
                return 404, b''
            return (307, f'{origin}/storage/{name}') if kind == 'blobs' else (200, registry[name])

        _, env, origin, requests = self.https({}, answer=answer)
        settings = self.work / 'settings'
        env['XDG_CONFIG_HOME'] = str(settings)
        host = origin.removeprefix('https://')

        def push(data):
            digest = 'sha256:' + hashlib.sha256(data).hexdigest()
            registry[digest] = data
            return digest

        def publish(layout, commit, tags=None, **claims):
            for blob in (layout / 'blobs/sha256').iterdir():
                self.assertEqual(push(blob.read_bytes()), f'sha256:{blob.name}')
            digest = json.loads((layout / 'index.json').read_text())['manifests'][0]['digest']
            bundle = push(attest(digest.removeprefix('sha256:'), commit=commit, **claims))
            holder = push(json.dumps({'config': {'digest': bundle}, 'layers': [{'digest': bundle}]}).encode())
            registry[digest.replace(':', '-')] = json.dumps({'manifests': [{'digest': holder, 'artifactType': 'application/vnd.dev.sigstore.bundle.v0.3+json'}]}).encode()
            for tag in tags or (f'{commit}-{platform}', f'latest-{platform}'):
                registry[tag] = registry[digest]
            return digest

        # Each run of these packages makes other bytes, so a result shows who made
        # it, and `app` gets another key whenever `lib` was compiled again.
        def package(name, *needs):
            command = 'mkdir /tmp/out/result; (cat text; cat /proc/sys/kernel/random/uuid; for d in deps/*/id; do [ -e $d ] && cat $d; done; true) >/tmp/out/result/id; cp /bin/busybox /tmp/out/result/tool'
            fields = ', '.join(f'{{ name: "{need}", version: "^1.0.0" }}' for need in needs)
            run = f'Run({{ toolchain: "node.lock", argv: ["/bin/sh", "-c", "{command}"], env: [], inputs: [Build.source("{name}/text", "text")].concat(needed.map(|one| Build.artifact(one.built, "result", "deps/${{one.name}}"))), outputs: [Build.output("result", "result")] }})'
            return f'Package.new({{ name: "{name}", version: "1.0.0", needs: [{fields}], build: |needed| Build.task("//{name}@1.0.0", "package", {run}) }})'

        plan = textwrap.dedent("""\
            app [plan] { pf: platform "PLATFORM", roc: "0.1.0" }

            import pf.Build
            import pf.Package
            import pf.Plan

            resolved = Package.resolve({ name: "//p", sources: [SOURCE], needs: [Package.require("NAME", "^1.0.0")] })

            plan : Plan
            plan = {
            	outputs: [
            		Build.target({ name: "//app", group: "runtime", outputs: ["result"] }, resolved.and_then(|all| Package.build(all, "NAME"))),
            		Build.task("//mine", "runtime", Capture({ toolchain: "node.lock", argv: ["/bin/echo", "SALT"], env: [], inputs: [], output: "mine" })),
            	],
            }
            """)
        offer = {'from': f'{host}/acme/tools/six', 'github': 7, 'workflow': 'acme/six/.github/workflows/publish.yml', 'ref': 'refs/heads/main'}
        theirs = self.work / 'theirs'
        # The publisher is someone else, with a store of their own.
        their_cache = self.user_cache(self.work / 'their-cache')
        by_them = env | {'XDG_CACHE_HOME': str(self.work / 'their-cache')}

        # The publisher also has a directory of links, which an archive must keep.
        links = '	Build.task("//tree", "runtime", Run({ toolchain: "node.lock", argv: ["/bin/sh", "-c", "mkdir -p t/d/e; cat /proc/sys/kernel/random/uuid >t/d/f; ln -s d/f t/l"], env: [], inputs: [Build.text("x", "x")], outputs: [Build.tree("t", "t")] })),\n\t],'
        exported = plan.replace('\n\t],', '\n' + links).replace('PLATFORM', '.out/platform/main.roc').replace('SOURCE', 'Here(Packages.all)').replace('NAME', 'app').replace('SALT', 'x').replace('import pf.Plan\n', 'import pf.Plan\nimport Packages\n').replace('plan = {\n', 'plan = {\n\texports: Packages.all,\n')

        def tools(**changes):
            said = offer | changes
            prebuilt = f'\tprebuilt: At({{ from: "{said["from"]}", github: {said["github"]}, workflow: "{said["workflow"]}", ref: "{said["ref"]}" }}),\n'
            files = {'plan.roc': exported.replace('plan = {\n', 'plan = {\n' + prebuilt), 'Packages.roc': f'import pf.Build\nimport pf.Package\n\nPackages := [].{{\n\tall : List(Package)\n\tall = [{package("app", "lib")}, {package("lib")}]\n}}\n',
                     'app/text': 'app\n', 'lib/text': 'lib\n'}
            for name, text in files.items():
                (theirs / name).parent.mkdir(parents=True, exist_ok=True)
                (theirs / name).write_text(text)
            return files

        def made(log, id, root):
            return (root / re.search(rf'^artifact //{id}/result: (.*)$', log, re.M)[1] / 'id').read_text()

        tools()
        commits = ['a' * 64, *(c * 40 for c in 'bcdef0')]

        def use(commit, salt='1', **changes):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode='w:gz') as tar:
                for name, text in tools(**changes).items():
                    info = tarfile.TarInfo(f'top/{name}')
                    info.size = len(text)
                    tar.addfile(info, io.BytesIO(text.encode()))
            url = f'https://codeload.github.com/acme/tools/tar.gz/{commit}'
            digest = hashlib.sha256(data.getvalue()).hexdigest()
            (self.shared / 'sources').mkdir(exist_ok=True)
            (self.shared / 'sources' / digest).write_bytes(data.getvalue())
            (self.work / 'six.lock').write_text(f'{digest} {url}\n')
            self.plan.write_text(plan.replace('PLATFORM', 'platform/main.roc').replace('SOURCE', f'Project({{ namespace: "acme", url: "{url}", directory: "" }})').replace('NAME', 'acme/app').replace('SALT', salt))

        def fresh():
            for place in (self.shared / 'actions', self.shared / 'store', self.out / 'published'):
                shutil.rmtree(place, ignore_errors=True)

        def refuses(*texts, **options):
            log = self.cli('build', code=1, env=env, **options)
            self.assertNotRegex(log, r'(compiling p:|building //(app|lib)@)')
            for text in texts:
                self.assertIn(text, log)
            return log

        self.cli('build', env=env)
        # Only a plan that says where its results go can publish them.
        self.assertIn('Give the plan a `prebuilt` first', self.cli('export', 'none', code=1, env=env))
        use(commits[0])
        # Without an answer, only what doesn't need the packages is built.
        log = refuses('github.com/acme/tools offers prebuilt results', 'signed by  github:acme/tools#7 at refs/heads/main', 'six trust github.com/acme/tools ')
        self.assertIn('building //mine', log)
        self.assertEqual(log.count('offers prebuilt results'), 1)
        self.assertFalse(settings.exists())
        self.cli('trust', 'acme', env=env, code=1)
        # What others compiled, on a cache server, doesn't answer for the user.
        env['SIX_CACHE_SERVER'], _, kept, *_ = self.cache_server()
        self.cli('decline', 'github.com/acme/tools', env=env)
        self.assertIn('compiling', self.cli('build', env=env))
        self.assertTrue(kept)
        fresh()
        self.assertNotIn('compiling', self.cli('build', env=env))
        fresh()
        (settings / 'six/publishers').unlink()
        refuses('github.com/acme/tools offers prebuilt results')
        del env['SIX_CACHE_SERVER']
        fresh()
        # Someone who compiled everything first gets the publisher's results
        # after a yes, although their own have the same keys.
        self.cli('decline', 'github.com/acme/tools', env=env)
        log = self.cli('build', env=env)
        self.assertEqual(re.findall('compiling (.*)', log), [f'p:acme/{name}@1.0.0 from github.com/acme/tools' for name in ('lib', 'app')])
        own = made(log, 'app@1.0.0', self.work)
        # Docker's default filter forbids what keeps the host name out of results.
        wrapper = self.work / 'bin/bwrap'
        wrapper.parent.mkdir()
        wrapper.write_text(f'#!/bin/bash\n[[ "$*" != *--hostname* ]] || exit 1\nexec {shutil.which("bwrap")} "$@"\n')
        wrapper.chmod(0o755)
        self.assertIn('HostNameNotFixed', self.cli('export', 'layout', code=1, env=by_them | {'PATH': f'{wrapper.parent}:{os.environ["PATH"]}'}, cwd=theirs))
        self.assertIn('has no public results yet', self.cli('export', 'layout', env=by_them, cwd=theirs))
        log = self.cli('build', env=by_them, cwd=theirs)
        original = made(log, 'app@1.0.0', theirs)
        publish(theirs / 'layout', commits[0])
        # Publishing again elsewhere keeps the bytes that readers may have.
        # That holds even where another workspace made its own.
        def forget():
            shutil.rmtree(theirs / '.out')
            for name in ('actions', 'store'):
                shutil.rmtree(their_cache / name)

        forget()
        self.assertNotEqual(made(self.cli('build', env=by_them, cwd=theirs), 'app@1.0.0', theirs), original)
        self.assertNotRegex(self.cli('export', 'again', env=by_them, cwd=theirs), 'building //(app@|lib@|mine|tree)')
        self.assertEqual((theirs / 'layout/index.json').read_text(), (theirs / 'again/index.json').read_text())
        # What this repository published counts for no other, which never said yes.
        forget()
        self.cli('export', 'more', env=by_them, cwd=theirs)
        name = lambda digest: digest.removeprefix('sha256:')
        manifest = json.loads((theirs / 'more/index.json').read_text())['manifests'][0]['digest']
        config = json.loads((theirs / 'more/blobs/sha256' / name(json.loads((theirs / 'more/blobs/sha256' / name(manifest)).read_text())['config']['digest'])).read_text())
        published = {action['key'] for action in config['actions']}
        self.assertEqual(len(published), 4)
        # Whoever uploads the results checks where the plan meant them to go.
        self.assertEqual(config['from'], offer['from'])
        self.assertEqual({path.name for path in (theirs / '.out/actions').iterdir()}, published)
        self.assertFalse(published & {path.name for path in (their_cache / 'actions').iterdir()})
        self.assertEqual(made(self.cli('build', env=by_them, cwd=theirs), 'app@1.0.0', theirs), original)
        self.assertNotEqual(own, original)
        self.cli('trust', 'github.com/Acme/tools', env=env)
        requests.clear()
        log = self.cli('build', env=env)
        self.assertNotIn('compiling', log)
        self.assertEqual(made(log, 'app@1.0.0', self.work), original)
        self.assertIn('/token?service=' + host + '&scope=repository:acme/tools/six:pull', requests)
        tool = next(self.shared.glob('store/*/result/tool'))
        self.assertTrue(os.access(tool, os.X_OK))
        self.assertEqual((settings / 'six/publishers').read_text(), 'trust github.com/acme/tools 7 acme/six/.github/workflows/publish.yml refs/heads/main\n')
        # A no drops them again, and nothing is asked of the network twice.
        self.cli('decline', 'github.com/acme/tools', env=env)
        self.assertEqual(made(self.cli('build', env=env), 'app@1.0.0', self.work), own)
        self.cli('trust', 'github.com/acme', env=env)
        self.cli('decline', 'github.com/acme/other', env=env)
        requests.clear()
        self.assertEqual(made(self.cli('build', env=env), 'app@1.0.0', self.work), own)
        (settings / 'six/publishers').write_text('trust github.com/acme\n')
        self.assertEqual(made(self.cli('build', env=env), 'app@1.0.0', self.work), original)
        self.assertEqual(requests, [])
        self.assertIn('trust github.com/acme/tools 7 ', (settings / 'six/publishers').read_text())

        # What came from the publisher's cache isn't kept again on another.
        fresh()
        server, _, kept, *_ = self.cache_server()
        self.assertIn('building //mine', self.cli('build', env=env | {'SIX_CACHE_SERVER': server}))
        self.assertTrue(kept)
        self.assertFalse({Path(path).name for path in kept} & published)

        # A new signer needs a new answer, once something would compile.
        fresh()
        use(commits[1], github=8)
        refuses('github.com/acme/tools changed who signs', 'acme/tools#8')
        # An offer's texts reach the terminal and the user's settings.
        fresh()
        use(commits[1], ref='refs/heads/main now')
        refuses('InvalidOffer', "A plan's `prebuilt` needs")
        # What was never published stops, unless this build may compile it.
        fresh()
        use(commits[1])
        refuses('it published nothing for commit bbbbbbbbbbbb on linux-x86_64', 'six build --compile acme/lib')
        self.assertIn('compiling p:acme/lib', self.cli('build', '--compile', 'acme/lib', code=1, env=env))
        self.assertIn('compiling p:acme/app', self.cli('build', '--compile', 'acme/app', env=env))
        # Other inputs than the publisher's.
        fresh()
        config = json.loads(registry['sha256:' + json.loads(registry[f'{commits[0]}-{platform}'])['config']['digest'].removeprefix('sha256:')])
        for action in config['actions']:
            action['key'] = action['key'][::-1]
        manifest = push(json.dumps({'config': {'mediaType': 'application/vnd.six.snapshot.v1+json', 'digest': push(json.dumps(config).encode())}, 'layers': []}).encode())

        def vouch(digest, commit, **claims):
            holder = push(json.dumps({'config': {'digest': digest}, 'layers': [{'digest': push(attest(digest.removeprefix('sha256:'), commit=commit, **claims))}]}).encode())
            registry[digest.replace(':', '-')] = json.dumps({'manifests': [{'digest': holder, 'artifactType': 'application/vnd.dev.sigstore.bundle.v0.3+json'}]}).encode()

        # A record cannot give a stored tree another's digest, on which later keys
        # would depend.
        real = json.loads((theirs / 'layout/index.json').read_text())['manifests'][0]['digest']
        false = json.loads(registry[json.loads(registry[real])['config']['digest']])
        tree, = (output for action in false['actions'] for output in action['outputs'] if output.get('tree'))
        self.assertTrue((their_cache / 'store' / tree['entry'] / 't').is_dir())
        tree['tree'] = 'f' * 64
        digest = push(json.dumps({'config': {'mediaType': 'application/vnd.six.snapshot.v1+json', 'digest': push(json.dumps(false).encode())}, 'layers': []}).encode())
        vouch(digest, commits[0])
        latest, registry[f'latest-{platform}'] = registry[f'latest-{platform}'], registry[digest]
        shutil.rmtree(theirs / '.out')
        tools()
        self.assertIn('its record names a tree that is not the one it stores', self.cli('export', 'false', env=by_them, cwd=theirs, code=1))
        registry[f'latest-{platform}'] = latest

        vouch(manifest, commits[1])
        registry[f'{commits[1]}-{platform}'] = registry[manifest]
        refuses('it built this from other inputs')
        # No attestation but the signer's own, for this commit, counts.
        real = json.loads((theirs / 'layout/index.json').read_text())['manifests'][0]['digest']
        registry[f'{commits[2]}-{platform}'] = registry[real]
        use(commits[2])
        for claims, reason in [
            ({'commit': commits[0]}, f'its commit is {commits[0]}, not {commits[2]}'),
            ({'commit': commits[2], 'id': '8'}, 'its repository number is 8, not 7'),
            ({'commit': commits[2], 'repository': 'evil/tools'}, 'its repository is https://github.com/evil/tools'),
            ({'commit': commits[2], 'ref': 'refs/heads/draft'}, 'its branch or tag is refs/heads/draft'),
            ({'commit': commits[2], 'workflow': 'acme/tools/.github/workflows/other.yml'}, 'its workflow is'),
            ({'commit': commits[2], 'runner': 'self-hosted'}, 'its machine is self-hosted'),
            ({'commit': commits[2], 'late': 3 * 86400}, 'CertificateExpired'),
        ]:
            fresh()
            vouch(real, **claims)
            refuses('SECURITY', reason)
        vouch(real, commits[2])
        index = registry.pop(real.replace(':', '-'))
        fresh()
        refuses('SECURITY', 'nothing attests them')
        registry[real.replace(':', '-')] = index
        # Neither does another file, even one with the right name.
        snapshot = json.loads(registry[real])['config']['digest']
        blobs = [f'sha256:{output["blob"]}' for action in json.loads(registry[snapshot])['actions'] if action['name'].startswith(('//app@', '//lib@')) for output in action['outputs']]
        self.assertEqual(len(blobs), 2)
        for name in (snapshot, *blobs):
            fresh()
            kept, registry[name] = registry[name], registry[name][:-1] + b'x'
            refuses('UntrustedResult')
            registry[name] = kept
        fresh()
        self.assertEqual(made(self.cli('build', env=env), 'app@1.0.0', self.work), original)
        fresh()
        shutil.rmtree(settings)

        def answer(typed, *options):
            terminal, side = pty.openpty()
            asked = subprocess.Popen([SIX, 'build', *options], cwd=self.work, env=env, stdin=side, stdout=side, stderr=side)
            os.close(side)
            os.write(terminal, typed)
            shown = b''
            with contextlib.suppress(OSError):
                while data := os.read(terminal, 4096):
                    shown += data
            os.close(terminal)
            return asked.wait(), shown

        # With --json, the offer is in an event, and nothing asks.
        code, shown = answer(b'yes\n', '--json')
        self.assertEqual(code, 1)
        self.assertNotIn(b'[yes/no]', shown)
        events = [json.loads(line) for line in shown.decode().splitlines() if line.startswith('{')]
        self.assertEqual((events[0]['group'], events[-1]['error']), ('runtime', 'Unanswered'))
        self.assertEqual(sum('offers prebuilt results' in e.get('detail', '') for e in events), 1)
        # A build that fails for another reason does not repeat an old question.
        works = self.plan.read_text()
        self.plan.write_text(works + 'nonsense')
        code, shown = answer(b'\x04')
        self.assertEqual(code, 1)
        self.assertNotIn(b'[yes/no]', shown)
        self.plan.write_text(works)
        # At a terminal, Six asks and then goes on. An empty reply is no answer.
        code, shown = answer(b'\nyes\n')
        self.assertEqual(code, 0, shown)
        self.assertEqual(shown.count(b'Download the prebuilt results of github.com/acme/tools? [yes/no]'), 2)
        self.assertNotIn(b'compiling', shown)
        self.assertEqual(made(self.cli('build', env=env), 'app@1.0.0', self.work), original)
        # A cache that is gone does not matter until something is missing.
        lost = env | {'CURL_CA_BUNDLE': '/dev/null'}
        self.assertEqual(made(self.cli('build', env=lost), 'app@1.0.0', self.work), original)

    def test_package_repository(self):
        # A repository of other people's packages builds Lua by itself, and for a
        # plan elsewhere that names it by commit. Lua's own has no files for Six.
        self.reuse_libc()
        example = self.work / 'packages-repository'
        shutil.copytree(ROOT / 'examples/packages', example, ignore=shutil.ignore_patterns('.out', 'result'))
        reader = self.work / 'reader'
        reader.mkdir()
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for path in example.iterdir():
                tar.add(path, f'packages-COMMIT/{path.name}')
        _, env, origin, _ = self.https({'/packages/tar.gz/COMMIT': data.getvalue()})
        # The packages come from this test's server, and Lua from GitHub.
        with open(env['CURL_CA_BUNDLE'], 'a') as bundle:
            bundle.write(Path('/etc/ssl/certs/ca-certificates.crt').read_text())
        (reader / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Package
            import pf.Plan

            lua = Package.use({ from: Archive("others", "ORIGIN/packages/tar.gz/COMMIT"), name: "lua", origins: ["https://codeload.github.com"] })

            plan : Plan
            plan = { outputs: [lua] }
            """).replace('ORIGIN', origin))
        self.cli('lock', cwd=reader, env=env)
        for repo in (example, reader):
            self.cli('build', cwd=repo, env=env)
            self.assertEqual(subprocess.check_output([repo / 'result/lua', '-e', 'print(_VERSION, 7 // 2)'], text=True), 'Lua 5.4\t3\n')
            self.assertNotIn('building //', self.cli('build', cwd=repo, env=env))

    def test_bootstrap(self):
        # A seed of 181 bytes runs where no toolchain has put a file, and the tools
        # that it leads to have the hashes that stage0-posix publishes for them.
        example = self.work / 'bootstrap'
        shutil.copytree(ROOT / 'examples/bootstrap', example, ignore=shutil.ignore_patterns('.out', 'result'))
        self.cli('build', 'stage0', cwd=example)
        answers = (example / 'result/answers').read_text().splitlines()
        self.assertEqual(len(answers), 19)
        self.assertEqual([line for line in answers if not line.endswith(': OK')], [])
        root = TOOLCHAINS / hashlib.sha256(b'\n').hexdigest() / 'root'
        self.assertEqual(sorted(path.name for path in root.iterdir()), ['dev', 'proc', 'tmp'])
        seed, = (self.shared / 'sources').glob('*/POSIX/x86/hex0-seed')
        built, = (self.shared / 'store').glob('*/hex0')
        self.assertEqual(len(built.read_bytes()), 181)
        self.assertEqual(built.read_bytes(), seed.read_bytes())
        # With the inputs as the root, a tool is at the path that it was built for
        # and the action starts in `/`. Six keeps `/tmp` for itself.
        (example / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import Stage0
            import pf.Build
            import pf.Plan

            sum = |name, path| Build.task("//${name}", name, Capture({
                toolchain: Build.inputs_as_root,
                argv: ["/usr/bin/sha256sum", "etc/words"],
                env: [],
                inputs: [Stage0.file("x86/bin/sha256sum", "usr/bin/sha256sum"), Build.text("six\\n", "etc/words"), Build.text("", path)],
                output: name,
            }))

            plan : Plan
            plan = { outputs: Stage0.builds.concat([sum("rooted", "usr/share/empty"), sum("hidden", "tmp/empty")]) }
            """))
        self.cli('build', 'rooted', cwd=example)
        self.assertEqual((example / 'result/rooted').read_text(), f"{hashlib.sha256(b'six' + bytes([10])).hexdigest()}  etc/words\n")
        self.assertIn('InvalidPath', self.cli('build', 'hidden', cwd=example, code=1))

    def test_root_layers(self):
        # Kept trees are the layers of a root. A later one replaces the files and
        # links of an earlier one, and the action writes to its own copy of each.
        repo = self.work / 'layers'
        (repo / '.out').mkdir(parents=True)
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            layer = |name, script| Build.task("//${name}", "layers", Run({
                toolchain: "node.lock", argv: ["/bin/sh", "-ec", "mkdir /tmp/out/root; cd /tmp/out/root; ${script}"], env: [{ name: "PATH", value: "/bin" }], inputs: [], outputs: [Build.tree("root", "")],
            }))

            on = |name| Build.overlay({ producer: "//${name}" }, "root", "")

            sees = |name, toolchain, inputs, script| Build.task("//${name}", name, Capture({ toolchain, argv: ["/bin/sh", "-ec", script], env: [{ name: "PATH", value: "/bin" }], inputs, output: name }))

            plan : Plan
            plan = {
                outputs: [
                    layer("base", "mkdir bin lib etc; cp /bin/busybox bin; cp /lib/ld-musl-x86_64.so.1 lib; ln -s busybox bin/sh; ln -s busybox bin/cat; echo base >etc/name; echo base >etc/kept; ln -s name etc/alias; chmod 600 etc/kept; ln etc/kept etc/twin; chmod 700 etc"),
                    layer("top", "mkdir etc usr; echo top >etc/name; ln -s kept etc/alias; ln -s ../bin usr/bin; ln -s /etc/kept etc/far; echo x >etc/gone; mkdir etc/more; echo x >etc/more/x"),
                    layer("less", "mkdir etc; touch etc/.wh.gone etc/.wh.more etc/.wh.never"),
                    layer("through", "mkdir -p usr/bin; echo x >usr/bin/x"),
                    layer("scratch", "mkdir tmp; echo x >tmp/x"),
                    sees("rooted", Build.inputs_as_root, [on("base"), on("top"), on("less")], "cat /etc/name /etc/kept /etc/alias /etc/far; echo mine >/etc/name; /usr/bin/cat /etc/name; busybox readlink /etc/alias; busybox ls -a /etc; busybox id -u; busybox stat -c %Y /etc/kept /bin/busybox; busybox stat -c %a /etc; busybox stat -c '%a %h' /etc/kept; busybox rm -r /usr; busybox mv /etc /cfg; cat /cfg/kept; busybox ls /"),
                    sees("mounted", Build.inputs_as_root, [on("base"), on("top"), on("less"), Build.text("own", "etc/own")], "cat /etc/own /etc/name; test $(busybox stat -c %d /) = $(busybox stat -c %d /tmp/out) && echo copied || echo mounted"),
                    sees("beside", "node.lock", [Build.text("own", "dir/etc/own"), Build.overlay({ producer: "//top" }, "root", "dir")], "cat dir/etc/own dir/etc/name; busybox readlink dir/etc/alias"),
                    sees("linked", Build.inputs_as_root, [on("base"), on("top"), on("through")], "true"),
                    sees("taken", Build.inputs_as_root, [on("base"), on("scratch")], "true"),
                    sees("hidden", Build.inputs_as_root, [on("base"), Build.text("x", "etc/name")], "true"),
                    sees("unrooted", "node.lock", [on("top")], "true"),
                ],
            }
            """))
        self.cli('build', 'rooted', cwd=repo)
        # A link can name a path of the root. A file `.wh.NAME` takes `NAME` away,
        # the user is 0, and every file of a layer is as old as the others. Each
        # has the mode of a new one and one name, whatever its action left. The
        # action can remove and move what the layers have.
        self.assertEqual((repo / 'result/rooted').read_text(), 'top\nbase\nbase\nbase\nmine\nkept\n.\n..\nalias\nfar\nkept\nname\ntwin\n0\n0\n0\n755\n644 1\nbase\nbin\ncfg\ndev\nlib\nproc\ntmp\n')
        self.assertEqual(sorted(path.read_text() for path in (self.shared / 'store').glob('*/root/etc/name')), ['base\n', 'top\n'])
        self.assertEqual({path.stat().st_mtime for path in (self.shared / 'store').glob('*/root')}, {0})
        # The layers are mounted beneath what the action writes where a sandbox
        # may have such a mount, and are copied where it may not.
        probe = self.shared / 'probe'
        for name in ['lower/kept', 'upper', 'work']:
            (probe / name).mkdir(parents=True)
        mounts = False
        with contextlib.suppress(OSError):
            os.mknod(probe / 'lower/gone', stat.S_IFCHR, 0)
            mounts = subprocess.run(['bwrap', '--unshare-all', '--uid', '0', '--gid', '0', '--ro-bind', '/', '/', '--tmpfs', '/tmp', '--overlay-src', probe / 'lower', '--overlay', probe / 'upper', probe / 'work', '/tmp/root', 'rmdir', '/tmp/root/kept'], capture_output=True).returncode == 0
        with contextlib.suppress(OSError):
            (probe / 'work/work').chmod(0o700)
        shutil.rmtree(probe)
        self.cli('build', 'mounted', cwd=repo)
        self.assertEqual((repo / 'result/mounted').read_text(), 'owntop\n' + ('mounted\n' if mounts else 'copied\n'))
        self.cli('build', 'beside', cwd=repo)
        self.assertEqual((repo / 'result/beside').read_text(), 'owntop\nkept\n')
        # No layer goes through an earlier one's link, or where Six or another
        # input has a mount. Only an action whose inputs are the root has one.
        for group, reason in [('linked', 'OverlappingInputPath'), ('taken', 'InvalidPath'), ('hidden', 'OverlappingInputPath'), ('unrooted', 'InvalidPath')]:
            self.assertIn(reason, self.cli('build', group, cwd=repo, code=1))

    def test_job_limit(self):
        for value in ['0', '257', 'auto']:
            self.assertIn('InvalidJobLimit', self.cli('build', env=dict(os.environ, SIX_JOBS=value), code=1))
            self.assertIn('InvalidDownloadLimit', self.cli('build', env=dict(os.environ, SIX_DOWNLOADS=value), code=1))
        self.serve()
        expected = os.environ.get('SIX_JOBS', min(8, len(os.sched_getaffinity(0))))
        self.assertIn(f'job limit {expected}', self.cli('status', env=dict(os.environ, SIX_JOBS='99')))
        self.cli('stop')

        # The first three of eight tasks must overlap, but a fourth cannot join them.
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = {
                outputs: List.repeat("x", 8).map_with_index(|_, i| Build.task("//t${i.to_str()}", "all", Capture({
                    toolchain: "node.lock",
                    argv: ["/bin/echo", "SLOT", i.to_str()],
                    env: [],
                    inputs: [],
                    output: "text",
                }))),
            }
            """))
        wrapper = self.work / 'bwrap'
        wrapper.write_text(f'''#!/bin/bash
set -eu
if [[ "$*" == *SLOT* ]]; then
  touch .out/active-$$ .out/arrived-$$
  trap 'rm .out/active-$$' EXIT
  for i in {{1..200}}; do
    arrivals=(.out/arrived-*)
    if (( ${{#arrivals[@]}} >= 3 )); then break; fi
    sleep .025
  done
  active=(.out/active-*)
  (( ${{#arrivals[@]}} >= 3 && ${{#active[@]}} <= 3 )) || exit 1
fi
{shutil.which('bwrap')} "$@"
''')
        wrapper.chmod(0o755)
        env = dict(os.environ, PATH=f"{self.work}:{os.environ['PATH']}", SIX_JOBS='3')
        self.assertEqual(self.cli('build', 'all', env=env).count('building //t'), 8)

    def test_longest_first(self):
        # Without times, actions start in the plan's order and share the CPU alike.
        tasks = [('quick0', 'true'), ('slow', 'sleep 2'), ('quick1', 'true'), ('quick2', 'true')]
        repo = self.workspace('repo', [(f'//{name}', 'runtime', f': 1; {script}; /bin/busybox nice > text{i}; /bin/busybox nproc >> text{i}', [f'Build.output("text{i}", "text{i}")']) for i, (name, script) in enumerate(tasks)])

        def build(repo, jobs, **extra):
            """The tasks in the order that they started. The next build runs them all again."""
            events = [json.loads(line) for line in self.cli('build', '--json', cwd=repo, env=dict(os.environ, SIX_JOBS=jobs, **extra), brief=True).splitlines() if line.startswith('{')]
            names = {event['id']: event['name'] for event in events if event['event'] == 'task'}
            plan = repo / 'plan.roc'
            plan.write_text(re.sub(r': (\d+);', lambda count: f': {int(count[1]) + 1};', plan.read_text()))
            return [names[event['id']] for event in events if event['event'] == 'started']

        def levels():
            """The priority that each task ran at."""
            return [int((repo / f'result/text{i}').read_text().split()[0]) for i in range(4)]

        def cpus():
            """How many CPUs each task had."""
            return [int((repo / f'result/text{i}').read_text().split()[1]) for i in range(4)]

        def listed(cpu):
            """The CPUs of a CPU's core."""
            ranges = [list(map(int, each.split('-'))) for each in Path(f'/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list').read_text().split(',')]
            return {one for each in ranges for one in range(each[0], each[-1] + 1)}

        mine = os.nice(0)
        every = os.sched_getaffinity(0)
        # Where a core has several CPUs, the first such core is set aside, if
        # that leaves more than one CPU.
        shared = next((core for core in (listed(cpu) & every for cpu in sorted(every)) if len(core) > 1), set())
        beside = len(every - shared) if len(every - shared) > 1 else len(every)
        self.assertEqual((build(repo, '1'), levels()), (['//quick0', '//slow', '//quick1', '//quick2'], [mine] * 4))
        # The action that took longest last time goes first.
        self.assertEqual(build(repo, '1')[0], '//slow')
        # It keeps the CPU: the tools that run beside it give way to it.
        build(repo, '2')
        self.assertEqual((levels()[1], sorted(levels())[2:]), (mine, [max(mine, 10)] * 2))
        # They also keep off one core where its CPUs share its speed, as the
        # build waits for that tool and not for its CPUs.
        self.assertEqual((cpus()[1], sorted(cpus())[:2]), (len(every), [beside] * 2))

        # A choice hides what it leads to. What it led to last time counts for
        # the action that it waits for, which here took no time itself.
        hidden = self.work / 'hidden'
        (hidden / '.out').mkdir(parents=True)
        (hidden / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |name, script| Build.task(name, "runtime", Run({
                toolchain: "node.lock", argv: ["/bin/sh", "-ec", ": 1; ${script}; echo > /tmp/out/text"], env: [{ name: "PATH", value: "/bin" }], inputs: [], outputs: [Build.output("text", "text")],
            }))

            later = sh("//first", "true").and_then(|built| Build.read(built, "text", |text| Ok(text))).and_then(|_| sh("//hidden", "sleep 3"))

            plan : Plan
            plan = { outputs: [sh("//known", "sleep 1"), Build.target({ name: "//later", group: "runtime", outputs: ["text"] }, later)] }
            """))
        build(hidden, '1')
        order = build(hidden, '1')
        self.assertLess(order.index('//first'), order.index('//known'))

        # With a cache server, more actions have a place than may run. What
        # waited for a tool starts when it ends, though less urgent actions
        # have waited for a turn all along. Six does not wait until the server
        # has what a tool made.
        self.share_results()
        early = []

        def store():
            """Takes the first result only once Six asks for something else."""
            if early:
                return
            early.append(False)
            asked = len(seen)
            for _ in range(100):
                if len(seen) > asked:
                    early[0] = True
                    return
                time.sleep(0.05)

        url, _, _, seen, _ = self.cache_server(store=store)
        chain = self.work / 'chain'
        (chain / '.out').mkdir(parents=True)
        (chain / 'plan.roc').write_text((hidden / 'plan.roc').read_text().replace('sh = |name, script|', 'sh = |name, script, inputs|').replace('inputs: []', 'inputs').split('later = ')[0] + textwrap.dedent("""\
            plan : Plan
            plan = { outputs: [sh("//first", "sleep 1", []).and_then(|built| sh("//second", "true", [Build.artifact(built, "text", "in")])), sh("//other0", "true 0", []), sh("//other1", "true 1", []), sh("//other2", "true 2", [])] }
            """))
        # Whichever action knows first that it has to run goes first.
        order = build(chain, '1', SIX_CACHE_SERVER=url)
        self.assertEqual((len(order), order[order.index('//first') + 1], early), (5, '//second', [True]))

        # The server gets results while the build runs, though every action
        # that is ready takes a place as soon as one is free. With two places,
        # no more than three actions have asked the server for theirs when the
        # first is done. Six sends it then, and not when a place stays free,
        # which is after the sixth.
        queue = self.work / 'queue'
        (queue / '.out').mkdir(parents=True)
        (queue / 'plan.roc').write_text((chain / 'plan.roc').read_text().split('plan = ')[0] + 'plan = { outputs: [%s] }\n' % ', '.join(f'sh("//each{i}", "sleep 0.2; true {i}", [])' for i in range(7)))
        asked = len(seen)
        build(queue, '1', SIX_CACHE_SERVER=url, SIX_DOWNLOADS='1')
        ways = [way for way, _ in seen[asked:]]
        self.assertEqual((ways.count('PEEK'), ways.count('PUT')), (7, 7))
        self.assertLess(ways.index('PUT'), 5)

    def test_download_limit(self):
        # Downloads that wait for an action take none of its slots.
        def stalled(data):
            for _ in range(200):
                if (self.shared / 'actions').exists() and any((self.shared / 'actions').iterdir()):
                    return data
                time.sleep(0.05)
            return b'no action ran'

        _, env, base, _ = self.https({f'/{i}': lambda i=i: stalled(str(i).encode()) for i in range(4)})
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            fetch = |i| Build.fetch({ name: "//data-${i}", group: "all", url: "BASE/${i}", digest: Sha256(Dict.from_list([DIGESTS]).get(i) ?? ""), unpack: File })

            plan : Plan
            plan = {
                outputs: [fetch("0"), fetch("1"), fetch("2"), fetch("3"), Build.task("//action", "all", Capture({
                    toolchain: "node.lock",
                    argv: ["/bin/echo", "ran"],
                    env: [],
                    inputs: [],
                    output: "text",
                }))],
            }
            """).replace('BASE', base).replace('DIGESTS', ', '.join(f'("{i}", "{hashlib.sha256(str(i).encode()).hexdigest()}")' for i in range(4))))
        log = self.cli('build', 'all', '--json', env=env | {'SIX_JOBS': '1', 'SIX_DOWNLOADS': '2'}, brief=True)
        events = [json.loads(line) for line in log.splitlines()]
        self.assertEqual((events[1]['jobs'], events[1]['downloads']), (1, 2))
        fetches = {e['id'] for e in events if e.get('kind') == 'fetch'}
        running, most = 0, 0
        for e in events:
            if e.get('id') in fetches:
                running += {'started': 1, 'finished': -1}.get(e['event'], 0)
                most = max(most, running)
        self.assertEqual(most, 2)

    def test_failures(self):
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |name, group, script, inputs| Build.task(name, group, Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-c", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs,
                outputs: [Build.output("text", "text")],
            }))

            ok = |name, inputs| sh(name, "x", "echo ${name} >/tmp/out/text", inputs)

            after = |name, build| build.and_then(|built| ok(name, [Build.artifact(built, "text", "in")]))

            broken = sh("//broken", "x", "echo first reason >&2; exit 1", [])

            choose = |name, group, next| Build.target({ name, group, outputs: ["text"] }, ok("//data", []).and_then(|data| Build.read(data, "text", |text| Ok(text))).and_then(next))

            plan : Plan
            plan = {
                outputs: [
                    after("//top", after("//user", broken)).and_then(|top| Build.group("//all", "all", [top])),
                    sh("//also-broken", "all", "echo second reason >&2; exit 1", []),
                    choose("//refused", "all", |_| Build.fail("third reason")),
                    after("//chosen-user", choose("//chosen", "x", |_| sh("//part", "x", "echo fourth reason >&2; exit 1", []))).and_then(|built| Build.group("//choices", "all", [built])),
                    after("//fine-user", ok("//fine", [])).and_then(|built| Build.group("//last", "all", [built])),
                ],
            }
            """))
        env = dict(os.environ, SIX_JOBS='1')
        for brief in (True, False):
            shutil.rmtree(self.shared / 'actions', ignore_errors=True)
            log = self.cli('build', 'all', env=env, code=1, brief=brief)
            for number in ('first', 'second', 'third', 'fourth'):
                self.assertEqual(len(re.findall(f'^.*{number} reason$', log, re.M)), 1, log)
            self.assertRegex(log, r'(?m)^  fine-user  \d' if brief else r'(?m)^building //fine-user ')
            summary = log[log.index('\nfailed ') + 1:].splitlines()
            refused = [line for line in summary if 'refused' in line]
            self.assertEqual(len(refused), 1, log)
            self.assertCountEqual([line for line in summary if line not in refused], [
                'failed broken: BuildFailed', 'failed also-broken: BuildFailed', 'failed part: BuildFailed',
                'skipped user: needs broken', 'skipped top: needs broken', 'skipped chosen-user: needs part', 'six: BuildFailed'])
        # With one slot, nothing starts after the first failure. Without times,
        # that is the first in the plan.
        for path in (self.shared / 'actions').iterdir():
            path.unlink()
        (self.out / 'times.json').unlink()
        log = self.cli('build', 'all', '--fail-fast', env=env, code=1)
        self.assertIn('first reason', log)
        self.assertNotIn('second reason', log)
        self.assertTrue(log.endswith('did not start\nsix: BuildFailed\n'), log)

    def test_events(self):
        _, env, base, _ = self.https({'/data.txt': b'pinned'})
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            capture = |name, script, inputs| Build.task(name, "x", Capture({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-c", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs,
                output: "text",
            }))

            data = Build.fetch({ name: "//data", group: "x", url: "BASE/data.txt", digest: Sha256("DIGEST"), unpack: File })

            # One byte that is not UTF-8, and a last line without an end.
            slow = data.and_then(|file| capture("//slow", "cat in >&2; echo >&2; echo one; sleep 1; printf 'two\\\\377' >&2", [Build.artifact(file, "source", "in")]))

            broken = capture("//broken", "echo reason; exit 3", [])

            plan : Plan
            plan = {
                outputs: [
                    Build.target({ name: "//top", group: "top", outputs: ["text"] }, slow.and_then(|built| Build.read(built, "text", |_| Ok({}))).and_then(|_| capture("//picked", "echo picked", []))),
                    broken.and_then(|built| capture("//user", "cat in", [Build.artifact(built, "text", "in")])).and_then(|built| Build.group("//all", "broken", [built])),
                ],
            }
            """).replace('BASE', base).replace('DIGEST', hashlib.sha256(b'pinned').hexdigest()))

        def build(group, code=0):
            log = self.cli('build', group, '--json', env=env, code=code, brief=True)
            return [json.loads(line) for line in log.splitlines()]

        for served in (False, True):
            if served:
                server = subprocess.Popen([SIX, 'serve'], cwd=self.work, env=env)
                self.addCleanup(server.wait)
                self.addCleanup(server.kill)
                while not self.sock.exists():
                    time.sleep(0.01)
            for path in ('actions', 'sources'):
                shutil.rmtree(self.shared / path, ignore_errors=True)
            events = build('top')
            self.assertEqual([events[0]['event'], events[0]['version'], events[1]['event'], events[-1]['event']], ['begin', 1, 'ready', 'done'])
            tasks = {e['name']: e for e in events if e['event'] == 'task'}
            self.assertEqual({name: task['kind'] for name, task in tasks.items()},
                             {'//data': 'fetch', '//slow': 'action', '//top': 'choose', '//picked': 'action'})
            ids = {name: task['id'] for name, task in tasks.items()}
            self.assertEqual((tasks['//slow']['deps'], tasks['//top']['deps']), ([ids['//data']], [ids['//slow']]))
            of = lambda name: [e for e in events if e['event'] != 'task' and e.get('id') == ids[name]]
            self.assertEqual([e['event'] for e in of('//data')], ['started', 'finished'])
            self.assertEqual(of('//data')[-1]['bytes'], 6)
            first, *output, last = of('//slow')
            self.assertEqual((first['event'], {e['event'] for e in output}, last['event']), ('started', {'output'}, 'finished'))
            self.assertCountEqual(''.join(e['text'] for e in output).splitlines(), ['pinned', 'one', 'two\ufffd'])
            # What it printed before it slept came while it slept.
            self.assertLess(output[0]['time_ms'] + 500, output[-1]['time_ms'])
            self.assertGreaterEqual(last['duration_ms'], 1000)
            self.assertTrue((self.work / last['outputs'][0]['path']).read_text() == 'one\n')
            self.assertEqual([e['event'] for e in of('//top')], ['check', 'started', 'chosen', 'finished'])
            self.assertEqual((of('//top')[2]['result'], of('//top')[2]['tasks']), (ids['//picked'], [ids['//picked']]))
            self.assertEqual({key: events[-1][key] for key in ('ran', 'cached', 'results')},
                             {'ran': 4, 'cached': 0, 'results': [{'id': ids['//top'], 'parts': [ids['//picked']]}]})
            again = build('top')
            self.assertEqual({e['event'] for e in again}, {'begin', 'ready', 'task', 'check', 'cached', 'chosen', 'done'})
            # Cached or not, an action that has run has an estimate.
            expected = {e['name']: e.get('expected_ms') for e in again if e['event'] == 'task'}
            self.assertIsNone(expected.pop('//data'))
            self.assertGreaterEqual(expected['//slow'], 1000)
            self.assertNotIn(None, expected.values())

            events = build('broken', code=1)
            ids = {e['name']: e['id'] for e in events if e['event'] == 'task'}
            failure, = (e for e in events if e['event'] == 'finished')
            self.assertEqual((failure['id'], failure['error']), (ids['//broken'], 'BuildFailed'))
            self.assertIn('reason\n', failure['detail'])
            self.assertIn('reason\n', [(self.work / log).read_text() for log in failure['logs']])
            skipped, = (e for e in events if e['event'] == 'skipped' and e['id'] == ids['//user'])
            self.assertEqual(skipped['needs'], ids['//broken'])
            self.assertEqual(events[-1]['error'], 'BuildFailed')
            self.assertIn('The plan has no group nope', build('nope', code=1)[-1]['detail'])

            # The median of the last ten runs, for actions that still run. Six
            # ignores a file that it cannot read.
            times = self.out / 'times.json'
            today = int(time.time() // 86400)
            times.write_text(json.dumps([{'name': '//slow', 'day': today, 'ms': [9000, 1, 2, 3, 4, 700, 800, 900, 950, 960]},
                                         {'name': '//old', 'day': today - 91, 'ms': [1]}, {'name': '//kept', 'day': today - 80, 'ms': [1]}]))
            shutil.rmtree(self.shared / 'actions')
            self.assertEqual([e['expected_ms'] for e in build('top') if e.get('name') == '//slow'], [800])
            kept = {entry['name']: entry['ms'] for entry in json.loads(times.read_text())}
            self.assertEqual((kept['//slow'][:-1], len(kept['//slow'])), ([1, 2, 3, 4, 700, 800, 900, 950, 960], 10))
            self.assertEqual(('//old' in kept, '//kept' in kept, '//broken' in kept), (False, True, False))
            times.write_text('[{"name": 3')
            self.assertFalse([e for e in build('top') if 'expected_ms' in e])

    def test_long_logs(self):
        # Past 1 MiB, a log shows its end and says where the rest is.
        count = 60000
        lines = f'i=0; while [ $i -lt {count} ]; do echo line $i of a long log; i=$((i+1)); done; echo THE END'
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            env = [{ name: "PATH", value: "/bin" }]

            run = |name, script| Build.task("//${name}", name, Run({
                toolchain: "node.lock", argv: ["/bin/sh", "-c", script], env, inputs: [], outputs: [Build.output("text", "text")],
            }))

            captured = Build.task("//captured", "captured", Capture({
                toolchain: "node.lock", argv: ["/bin/sh", "-c", "LINES; exit 1"], env, inputs: [], output: "text",
            }))

            plan : Plan
            plan = { outputs: [run("log", "LINES; exit 1"), captured, run("passes", "LINES; echo >/tmp/out/text")] }
            """).replace('LINES', lines.replace('$', '\\$')))
        whole = ''.join(f'line {i} of a long log\n' for i in range(count)) + 'THE END\n'
        self.assertGreater(len(whole), 1 << 20)
        for group in ('log', 'captured', 'passes'):
            with self.subTest(group):
                log = self.cli('build', group, code=group != 'passes')
                shown, path, size = re.search(r'(?s)files only\)\n(.*)\(above is only the end of (\S+), which has (\d+) bytes\)\n', log).groups()
                self.assertEqual((int(size), (self.work / path).read_text()), (len(whole), whole))
                self.assertTrue(whole.endswith('\n' + shown))
                self.assertGreater(len(shown), (1 << 20) - 40)

    def test_self_build(self):
        # Start with just the source and the user cache. run.sh
        # builds stage one in a disposable workspace, then stage two here.
        shutil.rmtree(self.work / 'platform/targets')
        shutil.rmtree(self.out)
        subprocess.run(['bash', 'run.sh', 'self'], cwd=self.work, check=True, timeout=600)
        lines = (self.out / 'stage1.sha256').read_text().splitlines()
        self.assertEqual(len(lines), 5)
        for line in lines:
            digest, name = line.split()
            self.assertEqual(hashlib.sha256((self.work / 'result' / name).read_bytes()).hexdigest(), digest, name)
        warm = subprocess.check_output([self.out / 'six', 'build', 'self', '-v'], cwd=self.work, timeout=30)
        self.assertEqual(warm.count(b'cache hit //six:'), 5)

    def test_incomplete_install(self):
        (self.work / 'platform/targets/x64v1musl/rcrt1.o').write_bytes(b'incomplete')
        self.assertIn('IncompleteInstall', self.cli('build', code=1))
        self.assertFalse((self.out / 'six-configure').exists())

    def test_plan_platform(self):
        # Only Six's own platform may configure a plan.
        repo = self.work / 'elsewhere'
        shutil.copytree(self.work / 'platform', repo / 'evil')
        shutil.copytree(self.work / 'platform', repo / 'platform')
        plan = repo / 'plan.roc'
        own = 'app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }'
        body = '\n\nimport pf.Build\nimport pf.Plan\n\nplan : Plan\nplan = { outputs: [Build.group("//all", "runtime", [])] }\n'
        for header in (
            own.replace('.out/platform', 'evil'),
            own.replace('.out/platform/main.roc', 'https://127.0.0.1:1/evil.tar.zst'),
            own.replace('".out/platform/main.roc"', 'echo'),
            own.replace('.out', '\\u(2e)out'),
            own.replace('pf:', 'evil: platform "evil/main.roc", pf:'),
            own.replace('roc:', 'evil: platform "evil/main.roc", roc:'),
            f'# {own}\n' + own.replace('.out/platform', 'evil'),
            f'main! = |_| Ok({{}})\n# {own}',
        ):
            plan.write_text(header + body)
            self.assertIn('ForeignPlatform', self.cli('build', cwd=repo, code=1), header)
            self.assertFalse((repo / '.out/six-configure').exists(), header)

        # Its own platform goes by content, both in a checkout and in .out.
        with (repo / 'platform/Host.roc').open('a') as file:
            file.write('# changed\n')
        shutil.copy(ROOT / 'bootstrap.lock', repo)
        plan.write_text(own.replace('.out/', '') + body)
        log = self.cli('build', cwd=repo, code=1)
        self.assertIn('platform/Host.roc is not the one this six was built with', log)
        self.assertFalse((repo / '.out/six-configure').exists())
        plan.write_text(f'# A comment.\n{own}{body}')
        self.cli('build', cwd=repo)
        for name in ('Host.roc', 'targets/x64musl/libhost.a'):
            installed = repo / '.out/platform' / name
            installed.write_bytes(b'altered')
            self.cli('build', cwd=repo)
            self.assertEqual(installed.read_bytes(), (ROOT / 'platform' / name).read_bytes())

    def untrusted(self, name, toolchain='node.lock'):
        """A cloned repository, a user cache with only Six's toolchains, and a
        script that leaves a file if it ever runs outside a sandbox."""
        repo, marker = self.work / name / 'repo', self.work / name / 'escaped'
        (repo / '.out').mkdir(parents=True)
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = {
                outputs: [Build.task("//t", "runtime", Capture({
                    toolchain: "LOCK",
                    argv: ["/bin/sh", "-c", "echo output >&2"],
                    env: [],
                    inputs: [],
                    output: "text",
                }))],
            }
            """).replace('LOCK', toolchain))
        store = repo.parent / 'cache/six/.out/toolchains'
        store.mkdir(parents=True)
        for lock in ('bootstrap.lock', 'node.lock'):
            digest = hashlib.sha256((ROOT / lock).read_bytes()).hexdigest()
            (store / digest).symlink_to(TOOLCHAINS / digest)
        return repo, store, marker, f'#!/bin/sh\ntouch "{marker}"\n'.encode()

    def test_untrusted_locks(self):
        def tar(mode, **entries):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode=mode) as archive:
                for name, content in entries.items():
                    info = tarfile.TarInfo(name)
                    if isinstance(content, Path):
                        info.type, info.linkname = tarfile.SYMTYPE, str(content)
                    else:
                        info.size, info.mode = len(content), 0o755
                    archive.addfile(info, None if info.issym() else io.BytesIO(content))
            return data.getvalue()

        files = {}
        _, env, origin, _ = self.https(files)

        def lock(**archives):
            files.update({f'/{name}': data for name, data in archives.items()})
            return ''.join(f'{hashlib.sha256(data).hexdigest()} {origin}/{name}\n' for name, data in archives.items())

        def build(repo, store, code):
            return self.cli('build', cwd=repo, env=dict(env, XDG_CACHE_HOME=str(store.parents[2])), code=code)

        # An installer does not run: its components' files go where it would put them.
        for name in ('file', 'text'):
            repo, store, marker, evil = self.untrusted(f'installer-{name}', 'own.lock')
            text = lock(**{'tool.tar.xz': tar('w:xz', **{
                'tool/install.sh': evil, 'tool/components': b'part\n', 'tool/unlisted/bin/other': b'',
                'tool/part/manifest.in': b'file:bin/tool\n', 'tool/part/bin/tool': b'made\n',
            })})
            if name == 'file':
                (repo / 'own.lock').write_text(text)
            else:
                plan = repo / 'plan.roc'
                plan.write_text(plan.read_text().replace('own.lock', text.replace('\n', '\\n')))
            build(repo, store, 1)  # The toolchain has no shell.
            self.assertFalse(marker.exists())
            prefix = store / hashlib.sha256(text.encode()).hexdigest() / 'root/usr/local'
            self.assertEqual([str(path.relative_to(prefix)) for path in prefix.rglob('*')], ['bin', 'bin/tool'])
            self.assertEqual((prefix / 'bin/tool').read_text(), 'made\n')

        # A later archive cannot write through an earlier one's link.
        repo, store, marker, _ = self.untrusted('link', 'own.lock')
        (repo / 'own.lock').write_text(lock(**{
            'a.apk': tar('w:gz', out=marker.parent), 'b.apk': tar('w:gz', **{'out/escaped': b''}),
        }))
        self.assertIn('ToolchainUnavailable', build(repo, store, 1))
        self.assertFalse(marker.exists())

        # The repository's bootstrap.lock does not choose the Roc that runs on the host.
        repo, store, marker, evil = self.untrusted('compiler')
        (repo / 'bootstrap.lock').write_text(lock(**{'roc-own.tar.gz': tar('w:gz', **{
            'r/roc': evil, 'r/targets/x64musl/rcrt1.o': b'', 'r/targets/x64musl/libc.a': b'',
        })}))
        self.assertIn('building //t', build(repo, store, 0))
        self.assertFalse(marker.exists())

    def test_zig_mirrors(self):
        name = 'zig-x86_64-linux-0.0.0.tar.xz'
        official = f'https://ziglang.org/download/0.0.0/{name}'
        good, asked, tools = self.work / 'good', self.work / 'asked', self.work / 'bin'
        (self.work / 'zig-0').mkdir()
        (self.work / 'zig-0/zig').write_text('zig')
        subprocess.run(['tar', '-cJf', good, 'zig-0'], cwd=self.work, check=True)
        lock = self.work / 'own.lock'
        lock.write_text(f'{hashlib.sha256(good.read_bytes()).hexdigest()} {official}\n')
        tools.mkdir()
        # When ziglang.org is down, only the last bundled mirror that Six asks works.
        bundled = len(re.findall('^https://', (ROOT / 'provision.sh').read_text(), re.M))
        (tools / 'curl').write_text(textwrap.dedent(f"""\
            #!/bin/bash
            for arg; do
              [[ $arg != https://* ]] || url=$arg
              [[ $last != -o ]] || out=$arg
              last=$arg
            done
            echo "$url" >> {asked}
            case $url in
              */community-mirrors.txt) [[ $LIST ]] && printf '%s\\n' $LIST ;;
              {official}) [[ $LIST ]] && cp {good} "$out" ;;
              https://forged/*) echo forged > "$out" ;;
              https://slow/*) echo partial > "$out"; exit 28 ;;
              https://good/*) cp {good} "$out" ;;
              *) (( $(wc -l < {asked}) > {bundled} )) && cp {good} "$out" ;;
            esac
            """))
        (tools / 'curl').chmod(0o755)
        copy = lambda mirror: f'https://{mirror}/{name}?source=six'
        for case, (mirrors, expected) in enumerate([
            (['good'], [copy('good')]),
            (['forged', 'slow'], [copy('forged'), copy('slow'), official]),
            ([], None),  # ziglang.org is down.
        ]):
            with self.subTest(mirrors=mirrors):
                asked.write_text('')
                cache = self.work / f'mirrors-{case}'
                env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", XDG_CACHE_HOME=str(cache),
                           LIST=' '.join(f'https://{mirror}' for mirror in mirrors))
                subprocess.run(['bash', ROOT / 'provision.sh', lock], env=env, check=True)
                _, *archives = asked.read_text().splitlines()
                # Six shuffles the mirrors, and asks ziglang.org last.
                if expected:
                    self.assertEqual(sorted(archives[:-1]) + archives[-1:], expected)
                else:
                    self.assertEqual(len(set(archives)), bundled)
                    self.assertNotIn(official, archives)
                digest = hashlib.sha256(lock.read_bytes()).hexdigest()
                self.assertEqual((cache / 'six/.out/toolchains' / digest / 'root/zig').read_text(), 'zig')

    def test_untrusted_output_directory(self):
        # Nothing runs a toolchain that a repository brings in its own .out.
        digest = hashlib.sha256((ROOT / 'bootstrap.lock').read_bytes()).hexdigest()

        def plant(at, evil):
            shutil.copytree(ROOT / 'platform/targets/x64musl', at / 'root/targets/x64musl')
            (at / '.complete').touch()
            (at / 'root/roc').write_bytes(evil)
            (at / 'root/roc').chmod(0o755)

        for name in ('directory', 'linked-toolchain', 'linked-toolchains'):
            repo, store, marker, evil = self.untrusted(name)
            toolchains = repo / '.out/toolchains'
            if name == 'directory':
                plant(toolchains / digest, evil)
            else:
                plant(repo / 'tools' / digest, evil)
                if name == 'linked-toolchain':
                    toolchains.mkdir()
                    (toolchains / digest).symlink_to(f'../../tools/{digest}')
                else:
                    toolchains.symlink_to('../tools')
            log = self.cli('build', cwd=repo, env=dict(os.environ, XDG_CACHE_HOME=str(store.parents[2])))
            self.assertIn('building //t', log)
            self.assertFalse(marker.exists(), name)

        # Six's own checkout names its platform in another way.
        plant(self.out / 'toolchains' / digest, evil)
        self.cli('build', 'internal')
        self.assertFalse(marker.exists())

        # Six writes nothing through a link, which could lead to .git/config.
        repo, store, marker, _ = self.untrusted('links')
        env = dict(os.environ, XDG_CACHE_HOME=str(store.parents[2]))
        self.cli('build', cwd=repo, env=env)
        log, = (repo / '.out/work').glob('*.log')
        self.assertEqual(log.read_text(), 'output\n')
        for name in (f'work/{log.name}', 'configure.log', 'plan.json', 'graph.bin', 'executor.lock', 'locks', 'actions', 'work', ''):
            shutil.rmtree(repo / '.out')
            victim = repo.parent / 'victim'
            directory = name in ('locks', 'actions', 'work', '')
            victim.mkdir() if directory else victim.write_text('kept')
            link = repo / '.out' / name
            link.parent.mkdir(parents=True, exist_ok=True)
            link.symlink_to(victim)
            shutil.rmtree(store.parents[1] / 'actions', ignore_errors=True)
            text = self.cli('build', cwd=repo, env=env, code=0 if name.startswith('work/') else 1)
            if not name.startswith('work/'):
                self.assertIn('LinkedOutputDirectory', text)
            if directory:
                self.assertEqual(list(victim.iterdir()), [], name)
                victim.rmdir()
            else:
                self.assertEqual(victim.read_text(), 'kept', name)
                victim.unlink()
            link.unlink()
            (repo / '.out').mkdir(exist_ok=True)

    def test_untrusted_results(self):
        # Two actions, of which the second prints what the first one made.
        repo, store, _, _ = self.untrusted('results')
        env = dict(os.environ, XDG_CACHE_HOME=str(store.parents[2]), GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1')
        secret = repo.parent / 'secret/text'
        secret.parent.mkdir()
        secret.write_text('secret')
        first = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            first = Build.task("//first", "runtime", Capture({ toolchain: "node.lock", argv: ["/bin/echo", "honest"], env: [], inputs: [], output: "text" }))

            plan : Plan
            plan = { outputs: [first] }
            """)
        both = first.replace('[first]', """[first.and_then(|built| Build.task("//second", "runtime", Capture({
                toolchain: "node.lock", argv: ["/bin/cat", "in"], env: [], inputs: [Build.artifact(built, "text", "in")], output: "text",
            })))]""")

        def git(*args, cwd=repo):
            subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args], cwd=cwd, env=env, check=True, capture_output=True)

        def build(cwd):
            log = self.cli('build', cwd=cwd, env=env)
            text = cwd / log.split('artifact //second/text: ')[1].splitlines()[0]
            self.assertEqual(text.read_text(), 'honest\n', log)
            return log

        (repo / 'plan.roc').write_text(first)
        self.cli('build', cwd=repo, env=env)
        record, = (store.parents[1] / 'actions').iterdir()
        honest = record.read_text()
        (repo / 'plan.roc').write_text(both)
        (repo / '.gitignore').write_text('.out/\nresult\n')
        git('init', '-q')
        git('add', '.')
        git('commit', '-qm', 'honest')
        user = repo.parent / 'user'
        git('clone', '-q', repo, user)
        log = build(user)
        self.assertIn('cache hit //first', log)
        self.assertNotIn('dropped', log)

        # The first action's record names a file outside the store.
        forged = repo / '.out/actions' / record.name
        forged.parent.mkdir()
        forged.write_text('[{"name":"text","entry":"../../../secret"}]')

        # An .out that came with the files, with a real mark of this user's Six.
        (repo / '.out/roc-cache/planted').touch()
        copy = repo.parent / 'copy'
        shutil.copytree(repo, copy, symlinks=True, ignore=shutil.ignore_patterns('.git'))
        self.assertIn('Six did not make this .out', build(copy))
        self.assertFalse((copy / '.out/roc-cache/planted').exists())
        self.assertIn('cache hit //first', build(copy))

        # One that came in a clone, and one that a commit brings to Six's own.
        (repo / '.out/owner').unlink(missing_ok=True)
        git('add', '-f', '.out/actions')
        git('commit', '-qm', 'forged')
        clone = repo.parent / 'clone'
        git('clone', '-q', repo, clone)
        git('pull', '-q', '--ff-only', cwd=user)
        self.assertEqual((user / '.out/actions' / record.name).read_text(), forged.read_text())
        for workspace in (clone, user):
            self.assertIn('Git tracks files in .out', build(workspace))
        git('rm', '-rq', '--cached', '.out', cwd=user)
        build(user)
        self.assertNotIn('dropped', build(user))
        self.assertEqual(record.read_text(), honest)

    def test_untrusted_imports(self):
        # A plan reads the workspace's files, but none outside it.
        repo, store, _, _ = self.untrusted('imports')
        env = dict(os.environ, XDG_CACHE_HOME=str(store.parents[2]))
        (repo.parent / 'secret.txt').write_text('secret')
        (repo / 'inside.txt').write_text('inside')
        (repo / 'link.txt').symlink_to('../secret.txt')
        (repo / 'absolute.txt').symlink_to(repo.parent / 'secret.txt')
        (repo / 'up').symlink_to('..')
        (repo / 'pkg').mkdir()
        (repo / 'pkg/main.roc').write_text('package [Leak] {}\n')
        plan = lambda package, imports, text: textwrap.dedent(f"""\
            app [plan] {{ pf: platform ".out/platform/main.roc", roc: "0.1.0"{package} }}

            import pf.Build
            import pf.Plan
            {imports}

            plan : Plan
            plan = {{ outputs: [Build.fetch({{ name: "//t", group: "runtime", url: "https://127.0.0.1:1/${{{text}}}", digest: Sha256("{'0' * 64}"), unpack: File }})] }}
            """)
        written = repo / '.out/plan.json'

        def configure(source, code):
            (repo / 'plan.roc').write_text(source)
            written.unlink(missing_ok=True)
            return self.cli(cwd=repo, env=env, code=code)

        for path in ('../secret.txt', 'link.txt', 'absolute.txt', 'up/secret.txt'):
            source = plan('', f'import "{path}" as text : Str', 'text')
            self.assertIn('ConfigureFailed', configure(source, 1), path)
            self.assertFalse(written.exists(), path)
            self.assertIn('ConfigureFailed', self.cli('build', cwd=repo, env=env, code=1), path)
            self.assertFalse(written.exists(), path)

        leak = lambda path: f'import "{path}" as text : Str\n\nLeak := [].{{\n\tvalue : Str\n\tvalue = text\n}}\n'
        for package, imports, file, up in (('', 'import Leak', 'Leak.roc', '..'), (', pkg: "pkg/main.roc"', 'import pkg.Leak', 'pkg/Leak.roc', '../..')):
            source = plan(package, imports, 'Leak.value')
            for path, code in ((f'{up}/secret.txt', 1), (f'{up[:-2]}inside.txt', 0)):
                (repo / file).write_text(leak(path))
                configure(source, code)
                self.assertEqual(written.exists(), code == 0)
            self.assertIn('https://127.0.0.1:1/inside', written.read_text())

        # Packages from elsewhere are refused before Roc starts.
        for package in ('https://127.0.0.1:1/x.tar.zst', '../pkg/main.roc', 'pkg/../../pkg/main.roc', '/pkg/main.roc'):
            log = configure(plan(f', pkg: "{package}"', '', 'x'), 1)
            self.assertIn(f'uses the Roc package {package}, which is outside', log)
            self.assertIn('ForeignPackage', log)

    def test_remote_build(self):
        # The remote machine is this one behind a real sshd, with a user cache of its own.
        far = self.work / 'far'
        (far / 'six/.out').mkdir(parents=True)
        (far / 'six/.out/toolchains').symlink_to(TOOLCHAINS)
        for key in ('host', 'user'):
            subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', self.work / key], check=True)
        with socket.socket() as free:
            free.bind(('127.0.0.1', 0))
            port = free.getsockname()[1]
        sshd = subprocess.Popen(['/usr/sbin/sshd', '-D', '-e', '-f', '/dev/null', '-p', str(port), '-h', self.work / 'host',
                                 '-o', 'ListenAddress=127.0.0.1', '-o', 'PidFile=none', '-o', 'StrictModes=no', '-o', 'UsePAM=no',
                                 '-o', f'AuthorizedKeysFile={self.work}/user.pub', '-o', f'SetEnv=XDG_CACHE_HOME={far}'], stderr=subprocess.DEVNULL)
        self.addCleanup(sshd.wait)
        self.addCleanup(sshd.terminate)
        for _ in range(200):
            with socket.socket() as client:
                if client.connect_ex(('127.0.0.1', port)) == 0:
                    break
            time.sleep(0.01)
        ssh = self.work / 'bin/ssh'
        ssh.parent.mkdir()
        ssh.write_text(f'#!/bin/sh\nexec {shutil.which("ssh")} -F none -p {port} -i {self.work}/user -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$@"\n')
        ssh.chmod(0o755)
        env = dict(os.environ, PATH=f'{ssh.parent}:{os.environ["PATH"]}')

        repo = self.work / 'repo'
        (repo / 'src').mkdir(parents=True)
        for name in ('kept', 'secret', 'gone'):
            (repo / 'src' / name).write_text(name)
        (repo / '.gitignore').write_text('.out/\nsecret\n')
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |group, script, outputs| Build.task("//${group}", group, Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs: [Build.source("src", "src")],
                outputs,
            }))

            plan : Plan
            plan = { outputs: [
                sh("it's", "ls src > /tmp/out/list; ln -s list tree/link", [Build.output("list", "list"), Build.tree("tree", "tree")]),
                sh("fail", "echo went wrong; exit 3", [Build.output("x", "x")]),
                sh("first", "echo first > /tmp/out/first", [Build.output("first", "first")]).and_then(|first| Build.task("//chain", "chain", Run({
                    toolchain: "node.lock",
                    argv: ["/bin/sh", "-ec", "cat first > /tmp/out/last; echo last >> /tmp/out/last"],
                    env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                    inputs: [Build.artifact(first, "first", "first")],
                    outputs: [Build.output("last", "last")],
                }))),
            ] }
            """))
        subprocess.run(['git', 'init', '-q'], cwd=repo, check=True)
        subprocess.run(['git', 'add', '.'], cwd=repo, check=True)
        (repo / 'src/gone').unlink()
        listing, tree = repo / 'result/list', repo / 'result/tree'

        def build(*args, code=0):
            return self.cli('build', *args, '--remote', 'localhost', code=code, cwd=repo, env=env, brief=True)

        log = build("it's")
        self.assertIn('    result/list\n    result/tree\n1 run, 0 cached', log)
        # Only what Git would commit goes there, and only the results come back.
        self.assertEqual(listing.read_text(), 'kept\n')
        self.assertEqual(os.readlink(tree / 'link'), 'list')
        self.assertFalse((repo / '.out').exists())
        self.assertTrue(listing.resolve().is_relative_to(self.shared / 'store'))
        # A build here must run its own actions, and nothing else is left behind.
        self.assertFalse((self.shared / 'actions').exists())
        self.assertEqual(list((self.shared / 'work').iterdir()), [])

        # The next build reuses the remote machine's results, and does not send `result`.
        self.assertIn('0 run, 1 cached', build("it's"))
        there, = far.glob('six/remote/*/source')
        self.assertFalse((there / 'result').is_symlink())
        (repo / 'src/new').touch()
        (repo / 'src/kept').unlink()
        before = listing.resolve()
        log = build("it's", '--no-link')
        self.assertEqual(listing.resolve(), before)
        self.assertEqual(Path(log.split('✓')[1].splitlines()[1].strip()).read_text(), 'new\n')
        self.assertIn(str(self.shared / 'store'), log)
        self.assertNotIn(str(far), log)

        self.assertIn('went wrong', build('fail', code=1))
        self.assertIn('linked result/list\n', build("it's", '--fail-fast', '--compile', 'a b', '-v'))
        self.assertEqual(listing.read_text(), 'new\n')

        # CI gets the same as from a build here, and Six writes the files here.
        summary, junit = self.work / 'summary.md', self.work / 'six.xml'
        ci = lambda *args, code=0: self.cli('build', *args, '--remote', 'localhost', code=code, cwd=repo, brief=True,
                                            env=env | {'NO_COLOR': '1', 'GITHUB_ACTIONS': 'true', 'GITHUB_STEP_SUMMARY': str(summary)})
        self.assertIn('✗ fail failed after ', ci('fail', '--junit', str(junit), code=1))
        (case,), = ElementTree.parse(junit).getroot()
        self.assertEqual((case.get('name'), case[0].get('message')), ('fail', 'fail failed'))
        self.assertIn('\nwent wrong\n', case[0].text)
        self.assertIn('went wrong', summary.read_text())

        # What arrives must match its digest.
        shutil.rmtree(listing.resolve().parent)
        stored = far / 'six/store' / listing.resolve().parent.name / 'list'
        stored.chmod(0o644)
        stored.write_text('altered')
        self.assertIn('six: RemoteResultsInvalid', build("it's", code=1))
        self.assertFalse(listing.exists())
        stored.write_text('new\n')

        # Events are the same as here, and `done` names results that have arrived.
        (repo / 'result').unlink()
        events = [json.loads(line) for line in build("it's", '--json').splitlines()]
        self.assertEqual((events[0]['event'], events[-1]['event'], events[-1]['cached']), ('begin', 'done', 1))
        part, = events[-1]['results'][0]['parts']
        outputs, = (e['outputs'] for e in events if e['event'] == 'cached' and e['id'] == part)
        self.assertEqual({o['name']: Path(o['path']).exists() for o in outputs}, {'list': True, 'tree': True})
        self.assertEqual([link['path'] for link in events[-1]['links']], ['result/list', 'result/tree'])
        events = [json.loads(line) for line in build('fail', '--json', code=1).splitlines()]
        self.assertEqual([e['error'] for e in events if e['event'] == 'done'], ['BuildFailed'])

        # Builds here reuse all that a trusted host made, and only from exactly that host.
        env['XDG_CONFIG_HOME'] = str(self.work / 'config')
        here = lambda group: self.cli('build', group, cwd=repo, env=env, brief=True)
        trust = lambda answer, host, code=0: self.cli(answer, host, code=code, cwd=repo, env=env)
        for host in ('ssh:', 'ssh:-oProxyCommand=x', 'ssh:a b', 'ssh:a\ttrust', 'ssh://localhost'):
            self.assertIn('InvalidRemoteHost', trust('trust', host, code=1))
        trust('trust', 'ssh:LOCALHOST')
        build('chain')
        self.assertFalse((self.shared / 'actions').exists())
        trust('trust', 'ssh:localhost')
        trust('decline', 'ssh:LOCALHOST')
        self.assertIn('0 run, 2 cached', build('chain'))
        # An ignored file is an input only here, so what reads it is another action.
        self.assertIn('1 run, 1 cached', here('chain'))
        shutil.rmtree(self.shared / 'actions')
        (repo / 'src/secret').unlink()
        build('chain')
        self.assertIn('0 run, 2 cached', here('chain'))
        self.assertEqual((repo / 'result/last').read_text(), 'first\nlast\n')
        # The first result for an action stays.
        receipts = list((self.shared / 'actions').iterdir())
        self.assertEqual(len(receipts), 2)
        for path in receipts:
            path.write_text(path.read_text() + '\n')
        build('chain')
        self.assertTrue(all(path.read_text().endswith('\n') for path in receipts))
        trust('decline', 'ssh:localhost')
        shutil.rmtree(self.shared / 'actions')
        build('chain')
        self.assertFalse((self.shared / 'actions').exists())

        # An offer of prebuilt results fails the build, and says how to answer there.
        data = io.BytesIO()
        packed = 'Package.new({ name: "app", version: "1.0.0", build: |_| Build.task("//made", "package", Run({ toolchain: "node.lock", argv: ["/bin/true"], env: [], inputs: [Build.source("text", "text")], outputs: [Build.output("result", "result")] })) })'
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            prebuilt = 'prebuilt: At({ from: "ghcr.io/acme/tools/six", github: 7, workflow: "acme/six/.github/workflows/publish.yml", ref: "refs/heads/main" }), '
            for name, text in {'text': '', 'plan.roc': self.exporting.replace('plan = { ', 'plan = { ' + prebuilt),
                               'Packages.roc': f'import pf.Build\nimport pf.Package\n\nPackages := [].{{\n\tall : List(Package)\n\tall = [{packed}]\n}}\n'}.items():
                info = tarfile.TarInfo(f'top/{name}')
                info.size = len(text)
                tar.addfile(info, io.BytesIO(text.encode()))
        url = 'https://codeload.github.com/acme/tools/tar.gz/' + 'a' * 40
        digest = hashlib.sha256(data.getvalue()).hexdigest()
        (far / 'six/sources').mkdir(exist_ok=True)
        (far / 'six/sources' / digest).write_bytes(data.getvalue())
        (repo / 'six.lock').write_text(f'{digest} {url}\n')
        (repo / 'plan.roc').write_text(textwrap.dedent(f"""\
            app [plan] {{ pf: platform ".out/platform/main.roc", roc: "0.1.0" }}

            import pf.Build
            import pf.Package
            import pf.Plan

            resolved = Package.resolve({{ name: "//p", sources: [Project({{ namespace: "acme", url: "{url}", directory: "" }})], needs: [Package.require("acme/app", "^1.0.0")] }})

            plan : Plan
            plan = {{ outputs: [Build.target({{ name: "//app", group: "runtime", outputs: ["result"] }}, resolved.and_then(|all| Package.build(all, "acme/app")))] }}
            """))
        log = build(code=1)
        self.assertRegex(log, rf'on the remote machine.*\n  {far}/six/remote/six-\w+ trust github.com/acme/tools ')
        self.assertIn('six: Unanswered', log)
        self.cli('build', '--remote', f'-oProxyCommand=touch {repo}/ran', code=1, cwd=repo, env=env, brief=True)
        self.assertFalse((repo / 'ran').exists())

    def test_artifact_bytes(self):
        self.serve()
        self.assertEqual(self.cli('build').count('building //app:'), 3)
        source = self.work / 'demo/src/message.txt'
        source.write_text('changed bytes\n')
        log = self.cli('build')
        self.assertEqual(log.count('building //app:'), 2, log)
        binary = self.work / log.split('artifact //app:server/cargo/six-demo: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary]), b'CHANGED BYTES\n')
        source.write_text('CHANGED bytes\n')
        log = self.cli('build')
        self.assertIn('building //app:generate', log)
        self.assertIn('cache hit //app:server', log)
        # For another target, Cargo still links the build script for this machine.
        self.reuse_oils()
        log = self.cli('build', '--target', 'arm64-linux')
        self.assertEqual(self.machine(log.split('artifact //app:server/cargo/six-demo: ')[1].splitlines()[0]), 183)

    def test_short_output(self):
        # What people see: what ran, what they got and where it is.
        def build(*args, code=0):
            return self.cli('build', *args, code=code, brief=True)

        for served in (False, True):
            if served:
                self.serve()
                shutil.rmtree(self.shared / 'actions')
            log = build()
            self.assertRegex(log, r'\A  app:generate  \d+\.\d s\n  app:server/cargo  \d+\.\d s\n✓ app:server\n    result/six-demo\n3 run, 0 cached, \d+\.\d s\n\Z')
            self.assertTrue((self.work / log.splitlines()[3].strip()).is_file())
            self.assertRegex(build(), r'\A✓ app:server\n    result/six-demo\n0 run, 3 cached, \d+\.\d s\n\Z')
            # A failure shows the log of the step that failed, and no other.
            log = build('probe', code=1)
            self.assertIn('undeclared input was unavailable', log)
            self.assertNotIn('Build order', log)
            self.assertNotIn('cache hit', log)
            self.assertIn('runtime   //app:server\n', build('nope', code=1))
            groups = self.cli()
            self.assertIn('runtime   //app:server\n', groups)
            self.assertNotIn('/0', groups)
        self.assertRegex(build('crates'), r'(?m)^✓ cargo:app\n    result/app$')
        self.plan.write_text(self.plan.read_text() + '\nbroken = 1 + "x"\n')
        self.assertIn('type mismatch', build(code=1).lower())

    def test_ci_output(self):
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Ci
            import pf.Plan

            sh = |name, script, inputs| Build.task("//${name}", "x", Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-c", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs,
                outputs: [Build.output("text", "text")],
            }))

            lint = sh("lint", "echo '::error::from a tool'; printf 'no end' | tee /tmp/out/text", [])

            silent = sh("silent", "echo >/tmp/out/text", [])

            # Its log holds what would end the log in Markdown and XML.
            broken = sh("broken", "i=0; while [ $i -lt 250 ]; do echo line $i; i=$((i+1)); done; echo '```'; echo '</pre></failure>]]>&'; printf '\\\\033[31mred\\\\033[0m\\\\001 \\\\357\\\\277\\\\277\\\\n'; sleep 1; exit 1", [])

            # A dependency's log shows only if it fails.
            quiet = sh("quiet", "echo hidden | tee /tmp/out/text", []).quiet()

            fails = sh("fails", "echo shown; exit 1", []).quiet()

            user = broken.and_then(|built| sh("user", "echo >/tmp/out/text", [Build.artifact(built, "text", "in")]))

            # A job can wait for data that another task builds.
            chosen = lint.and_then(|built| Build.read(built, "text", |_| Ok({}))).and_then(|_| sh("chosen", "echo why; exit 1", []))

            plan : Plan
            plan = {
                outputs: [
                    user.and_then(|built| Build.group("//all", "all", [built])),
                    lint.and_then(|built| Build.group("//more", "all", [built])),
                ],
                workflows: [
                    Ci.workflow("ci", {
                        on: [Push("main")],
                        jobs: [Ci.job("lint", [lint, silent, quiet]), Ci.job("build", [broken]), Ci.job("test", [user, lint]), Ci.job("pick", [chosen]), Ci.job("dep", [fails])],
                    }),
                    Ci.workflow("nightly", { on: [Push("main"), PullRequest], jobs: [Ci.job("lint", [lint])] }),
                ],
            }
            """).replace('$i', '\\$i').replace('$((', '\\$(('))
        summary, junit = self.work / 'summary.md', self.work / 'reports/junit.xml'

        def ci(*args, code=0, **env):
            summary.write_text('Before.\n')
            log = self.cli(*args, '--junit', 'reports/junit.xml', code=code, brief=True,
                           env=dict(os.environ, NO_COLOR='', GITHUB_ACTIONS='true', GITHUB_STEP_SUMMARY=str(summary)) | env)
            suite, = ElementTree.parse(junit).getroot()
            text = summary.read_text()
            self.assertTrue(text.startswith('Before.\n## '), text)
            rows = [[cell.replace('`', '').strip() for cell in line.split('|')[2:4]]
                    for line in text.splitlines() if re.match(r'\| [✅❌⚪] ', line)]
            return log, text, dict(rows), suite

        log, text, rows, suite = ci('ci', 'push', 'main', code=1)
        # The marks have the colors that a terminal gets.
        for mark in ('::group::\x1b[32m✓\x1b[0m ', '\n\x1b[32m✓\x1b[0m ', '\n\x1b[31m✗\x1b[0m '):
            self.assertIn(mark, '\n' + log)
        log = re.sub(r'\x1b\[\d*m', '', log)
        self.assertEqual([re.sub(r'  \d.*', '', line) for line in log.splitlines() if line.startswith('::')],
                         ['::group::✓ lint', '::error::from a tool', '::endgroup::', '::group::54 earlier lines', '::endgroup::'])
        # A fold holds the log, and the end of a failed one is in sight.
        fold = log[log.index('::group::✓ lint'):log.index('::endgroup::')]
        self.assertIn('\n::error::from a tool\nno end\n', fold)
        self.assertIn('\n✓ silent  ', '\n' + log)
        self.assertIn('\n✓ quiet  ', '\n' + log)
        self.assertNotIn('hidden', log)
        self.assertIn('\nshown\n', log)
        shown = log[log.rindex('::endgroup::'):]
        self.assertIn('line 249\n', shown)
        self.assertNotIn('line 51\n', shown)

        self.assertEqual(rows, {'ci/lint': 'passed', 'ci/build': 'failed: broken', 'ci/test': 'failed: broken', 'ci/pick': 'failed: chosen', 'ci/dep': 'failed: fails', 'nightly/lint': 'passed'})
        self.assertEqual(text.count('### '), 3)
        # The log holds a fence, so the one around it is longer.
        self.assertRegex(text, r'(?s)\n````text\n.*\n```\n</pre></failure>\]\]>&\n.*\n````\n')
        self.assertNotIn('line 51\n', text)
        self.assertIn('run `six build ci/build`.', text)
        self.assertEqual([suite.get(name) for name in ('name', 'tests', 'failures', 'errors', 'skipped')], ['push main', '6', '4', '0', '0'])
        cases = {case.get('name'): case.find('failure') for case in suite}
        self.assertEqual({name for name, failure in cases.items() if failure is None}, {'ci/lint', 'nightly/lint'})
        self.assertIn('</pre></failure>]]>&\nred ', cases['ci/test'].text)
        self.assertEqual(cases['ci/pick'].get('message'), 'chosen failed')

        # A target that only needs a failed task is blocked. --json has the same checks.
        log, text, rows, suite = ci('build', 'all', '--json', code=1)
        events = [json.loads(line) for line in log.splitlines()]
        names = {e['id']: e['name'] for e in events if e['event'] == 'task'}
        self.assertEqual([(names[e['id']], e['group']) for e in events if e['event'] == 'check'], [('//user', 'all'), ('//lint', 'all')])
        self.assertEqual(rows, {'user': 'blocked: broken', 'lint': 'cached'})
        self.assertEqual(suite[0].find('failure').get('message'), 'needs broken, which failed')

        # The client of a server writes the files, from its own directory.
        server = self.serve()
        log, text, rows, _ = ci('ci', 'pull_request', NO_COLOR='1')
        self.assertIn('✓ lint\n', log)
        self.assertNotIn('\x1b', log)
        self.assertEqual(rows, {'nightly/lint': 'cached'})
        _, text, rows, suite = ci('ci', 'push', 'next')
        self.assertIn('has nothing to run', text)
        self.assertEqual((rows, suite.get('tests')), ({}, '0'))
        self.cli('stop')
        server.wait(timeout=5)

        # A plan that does not compile has no checks, but still fails.
        self.plan.write_text(self.plan.read_text() + '\nwrong = 1 + "x"\n')
        _, text, rows, suite = ci('build', 'ci', code=1)
        self.assertEqual((rows, suite.get('failures')), ({}, '1'))
        self.assertIn('type mismatch', suite[0][0].text.lower())
        self.assertIn('type mismatch', text.lower())
        self.assertIn('--junit', self.cli('build', '-v', '--junit', 'x', code=2, brief=True))

        # Elsewhere, no log folds and the whole of a failed one shows.
        self.plan.write_text(self.plan.read_text().replace('\nwrong = 1 + "x"\n', ''))
        log = self.cli('build', 'ci/build', code=1, brief=True)
        self.assertIn('line 0\n', log)
        self.assertNotIn('\n::', log)

    def test_terminal(self):
        # A terminal shows a step while it runs. Its output cannot move the cursor.
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = {
                outputs: [
                    Build.task("//slow", "all", Capture({
                        toolchain: "node.lock",
                        argv: ["/bin/sh", "-c", "printf 'half\\\\033[2Jway\\\\n'; sleep 1; echo reason; exit 1"],
                        env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                        inputs: [],
                        output: "text",
                    })),
                ],
            }
            """))

        def build(**env):
            base = {name: value for name, value in os.environ.items() if name != 'NO_COLOR'}
            main, terminal = pty.openpty()
            process = subprocess.Popen([SIX, 'build', 'all'], cwd=self.work, env=base | {'TERM': 'xterm'} | env, stdout=terminal, stderr=terminal)
            os.close(terminal)
            text = b''
            # Linux reports the closed terminal as an error.
            with contextlib.suppress(OSError):
                while data := os.read(main, 65536):
                    text += data
            os.close(main)
            self.assertEqual(process.wait(), 1)
            return text.decode()

        for served in (False, True):
            if served:
                self.serve()
            text = build()
            self.assertNotIn('\x1b[2J', text)
            frames = [re.sub(r'\x1b\[[?\d;]*[a-zA-Z]', '', frame) for frame in text.split('\x1b[?2026h')]
            self.assertTrue(any(re.search(r'slow +0\.\ds +halfway', frame) for frame in frames), text)
            self.assertRegex(frames[-1], r'│ reason\r\n(?s:.*)✗ slow\r\nall failed in \d\.\ds  1 failed\r\n\Z')
        for plain in ({'NO_COLOR': '1'}, {'TERM': 'dumb'}):
            text = build(**plain)
            self.assertNotIn('\x1b[?', text)
            self.assertTrue(text.endswith('failed slow: BuildFailed\r\nsix: BuildFailed\r\n'), text)

    def test_content_addressed_store(self):
        def plan(tasks):
            self.plan.write_text(textwrap.dedent("""\
                app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Plan

                sh = |name, script, inputs, outputs| Build.task(name, "runtime", Run({
                    toolchain: "node.lock",
                    argv: ["/bin/sh", "-ec", script],
                    env: [{ name: "PATH", value: "/bin" }],
                    inputs,
                    outputs: [Build.output("text", "text")].concat(outputs),
                }))

                make = |name, script| sh(name, "${script} echo leaf > tree/leaf", [], [Build.tree("tree", "tree")])

                use = |name, built| sh(name, "cat text tree/leaf > /tmp/out/text", [Build.artifact(built, "text", "text"), Build.artifact(built, "tree", "tree")], [])

                plan : Plan
                plan = { outputs: [TASKS] }
                """).replace('TASKS', tasks))

        build = lambda: self.cli('build', '--no-link')
        entries = lambda: sorted(path.name for path in (self.shared / 'store').iterdir())
        ran = lambda log: re.findall(r'^building (\S+)', log, re.M)
        plan('make("//a", "echo same > /tmp/out/text;").and_then(|built| use("//use", built))')
        self.assertEqual(ran(build()), ['//a', '//use'])
        first = entries()
        self.assertEqual(len(first), 3)

        # Names of tasks are not part of a key.
        plan('make("//b", "echo same > /tmp/out/text;").and_then(|built| use("//other", built))')
        self.assertEqual(ran(build()), [])

        # Another action with the same outputs shares them, and what follows does not run.
        plan('make("//b", "echo sa > text; echo same > /tmp/out/text;").and_then(|built| use("//other", built))')
        self.assertEqual(ran(build()), ['//b'])
        self.assertEqual(entries(), first)

        # Only a different output adds an entry, whatever else the action made.
        plan('make("//b", "echo new > /tmp/out/text;")')
        self.assertEqual(ran(build()), ['//b'])
        self.assertEqual(len(entries()), 4)

        # An action whose outputs are gone runs again.
        shutil.rmtree(self.shared / 'store')
        self.assertEqual(ran(build()), ['//b'])
        self.assertEqual(len(entries()), 2)

    def workspace(self, name, tasks):
        """A workspace with tasks of (name, group, script, outputs)."""
        repo = self.work / name
        (repo / '.out').mkdir(parents=True)
        listed = ', '.join(f'sh("{task}", "{group}", "{script}", [{", ".join(outputs)}])' for task, group, script, outputs in tasks)
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |name, group, script, outputs| Build.task(name, group, Run({
                toolchain: "node.lock", argv: ["/bin/sh", "-ec", "cd /tmp/out; ${script}"], env: [{ name: "PATH", value: "/bin" }], inputs: [], outputs,
            }))

            plan : Plan
            plan = { outputs: [TASKS] }
            """).replace('TASKS', listed))
        return repo

    def test_cache_cleanup(self):
        # What no build has used for 30 days goes by itself.
        files = {'/kept': b'kept', '/dropped': b'dropped'}
        _, env, origin, _ = self.https(files)
        fetch = lambda name: f'Build.fetch({{ name: "//{name}:file", group: "{name}", url: "{origin}/{name}", digest: Sha256("{hashlib.sha256(files["/" + name]).hexdigest()}"), unpack: File }})'
        task = lambda name, group, output: f'Build.task("//{name}", "{group}", Capture({{ toolchain: "node.lock", argv: ["/bin/sh", "-c", "echo changed >>in; echo {name}"], env: [], inputs: [Build.text("x", "in")], output: "{output}" }}))'
        # `copies` writes to its copy of a stored file.
        copies = '''kept.and_then(|built| Build.task("//copies", "kept", Capture({ toolchain: "node.lock", argv: ["/bin/sh", "-c", "echo more >>in; cat in"], env: [], inputs: [Build.artifact(built, "one", "in")], output: "copied" })))'''
        self.plan.write_text(f'app [plan] {{ pf: platform "platform/main.roc", roc: "0.1.0" }}\n\nimport pf.Build\nimport pf.Plan\n\nkept = {task("made", "kept", "one")}\n\nplan : Plan\nplan = {{ outputs: [kept, {copies}, {fetch("kept")}, {task("dropped", "dropped", "two")}, {fetch("dropped")}, {task("three", "pair", "three")}, {task("four", "pair", "four")}] }}\n')
        toolchains = self.shared / '.out/toolchains'
        real = toolchains.resolve()
        toolchains.unlink()
        toolchains.mkdir()
        for place in real.iterdir():
            (toolchains / place.name).symlink_to(place)
        node = real / hashlib.sha256((self.work / 'node.lock').read_bytes()).hexdigest() / '.complete'

        def age(days):
            old = time.time() - days * 86400
            for place in [*(p for name in ('actions', 'store', 'sources') for p in (self.shared / name).iterdir()), self.shared / 'cleaned', node]:
                os.utime(place, (old, old))

        def entries():
            return {path.name for path in self.shared.glob('store/*/*')}

        def build(group, *options, **more):
            return self.cli('build', group, *options, env=env, brief=True, **more)

        for group in ('kept', 'dropped'):
            self.assertNotIn('Six deleted', build(group, '--no-link'))
        self.assertEqual(entries(), {'one', 'copied', 'two'})
        copied, = self.shared.glob('store/*/copied')
        self.assertEqual(copied.read_text(), 'made\nmore\n')
        self.assertEqual(copied.stat().st_mode & 0o777, 0o444)
        # An old toolchain, with a directory that its owner cannot write to.
        dead = toolchains / 'dead'
        (dead / 'root/locked').mkdir(parents=True)
        (dead / 'root/locked/file').write_text('x' * 5000)
        (dead / '.complete').touch()
        os.utime(dead / '.complete', (0, 0))
        (dead / 'root/locked').chmod(0o555)
        # So are copies that remote builds left.
        remote = self.shared / 'remote'
        for name in ('old', 'new'):
            (remote / name / 'source').mkdir(parents=True)
            for place in (remote / name / 'lock', remote / f'six-{name}'):
                place.touch()
                if name == 'old':
                    os.utime(place, (0, 0))
        # A build that only hits the cache keeps what it hits.
        age(31)
        log = build('kept', '--no-link')
        self.assertIn('0 run', log)
        self.assertRegex(log, r'Six deleted .* that no build used for 30 days')
        self.assertEqual(entries(), {'one', 'copied'})
        self.assertEqual({path.name for path in (self.shared / 'sources').iterdir()}, {hashlib.sha256(b'kept').hexdigest()})
        self.assertEqual(len(list((self.shared / 'actions').iterdir())), 2)
        self.assertFalse(dead.exists())
        self.assertEqual({path.name for path in remote.iterdir()}, {'new', 'six-new'})
        self.assertFalse((self.shared / 'trash').exists())
        self.assertGreater(node.stat().st_mtime, time.time() - 3600)
        self.assertIn('0 run', build('kept', '--no-link'))

        # Once a day is enough.
        self.assertIn('2 run', build('dropped', '--no-link'))
        age(31)
        os.utime(self.shared / 'cleaned')
        self.assertNotIn('Six deleted', build('kept', '--no-link'))
        self.assertIn('two', entries())
        # A cleanup waits for no build, and a build waits for a cleanup.
        age(31)
        with open(self.shared / 'lock') as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            self.assertNotIn('Six deleted', build('kept', '--no-link'))
            self.assertIn('two', entries())
            fcntl.flock(lock, fcntl.LOCK_UN)
            fcntl.flock(lock, fcntl.LOCK_EX)
            waiting = subprocess.Popen([SIX, 'build', 'kept', '--no-link'], cwd=self.work, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            with self.assertRaises(subprocess.TimeoutExpired):
                waiting.wait(2)
            fcntl.flock(lock, fcntl.LOCK_UN)
            self.assertIn(b'Six deleted', waiting.communicate(timeout=60)[0])
        self.assertNotIn('two', entries())

        # What a `result` leads to stays, through a directory of links too.
        build('pair')
        self.assertEqual({path.name for path in (self.work / 'result').iterdir()}, {'three', 'four'})
        age(400)
        # The next cleanup finishes one that died.
        (self.shared / 'trash/old/locked').mkdir(parents=True)
        (self.shared / 'trash/old/locked/file').touch()
        (self.shared / 'trash/old/locked').chmod(0o555)
        for place in ('work', 'incremental'):
            for name in ('dead', 'live'):
                (self.shared / place / name).mkdir(parents=True)
            os.utime(self.shared / place / 'dead', (0, 0))
        build('kept', '--no-link')
        self.assertFalse((self.shared / 'trash').exists())
        # No build runs during a cleanup, so its scratch space is a dead build's.
        self.assertEqual(list((self.shared / 'work').iterdir()), [])
        self.assertEqual([path.name for path in (self.shared / 'incremental').iterdir()], ['live'])
        self.assertEqual((self.work / 'result/three').read_text(), 'three\n')
        self.assertIn('0 run', build('pair', '--no-link'))
        age(400)
        (self.work / 'result').unlink()
        build('kept', '--no-link')
        self.assertEqual(entries(), {'one', 'copied'})
        self.assertEqual(list((self.shared / 'roots').iterdir()), [])
        # A cleanup that fails is not the build's problem.
        age(31)
        (self.shared / 'actions/broken').write_text('{')
        self.assertIn('Six could not clean up its cache', build('kept', '--no-link'))

    def test_full_disk(self):
        # With little space left, what was used least recently goes before its time,
        # but nothing from the last day and nothing that a `result` needs.
        task = lambda name: f'Build.task("//{name}", "{name}", Run({{ toolchain: "node.lock", argv: ["/bin/sh", "-c", "head -c 6000000 /dev/zero >/tmp/out/{name}; echo {name} >>/tmp/out/{name}"], env: [], inputs: [], outputs: [Build.output("{name}", "{name}")] }}))'
        self.plan.write_text(f'app [plan] {{ pf: platform "platform/main.roc", roc: "0.1.0" }}\n\nimport pf.Build\nimport pf.Plan\n\nplan : Plan\nplan = {{ outputs: [{", ".join(map(task, ["linked", "oldest", "older", "fresh", "last"]))}] }}\n')
        script = textwrap.dedent(f"""\
            set -e
            cache={self.shared}
            mkdir -p "$cache/.out"
            ln -s {(self.shared / '.out/toolchains').resolve()} "$cache/.out/toolchains"
            for name in oldest older fresh last; do {SIX} build $name --no-link; done
            {SIX} build linked
            touch -d '9 days ago' "$cache"/store/*
            for name in older:3 fresh:0 last:0; do touch -d "${{name#*:}} days ago" "$(dirname "$cache"/store/*/${{name%:*}})"; done
            head -c 32000000 /dev/zero >"$cache/filler"
            {SIX} build last --no-link
            echo left: $(ls "$cache"/store/*)
            """)
        result = subprocess.run(['bwrap', '--dev-bind', '/', '/', '--size', '64000000', '--tmpfs', self.shared, 'bash', '-c', script], cwd=self.work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertRegex(result.stdout, 'nearly full, so Six deleted 5.7MiB of what it used least recently')
        left = result.stdout.split('left: ')[1]
        for name, stays in [('linked', True), ('oldest', False), ('older', True), ('fresh', True), ('last', True)]:
            self.assertEqual(f' {name}' in left, stays, (name, result.stdout))

    def test_shared_store(self):
        text = 'Build.output("text", "text")'
        ran = lambda log: re.findall(r'^building (\S+)', log, re.M)
        slow = ('//slow', 'runtime', 'sleep 2; cat /proc/sys/kernel/random/uuid > text', [text])

        def together(*repos, **options):
            builds = [subprocess.Popen([SIX, 'build', '-v'], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **options) for repo in repos]
            logs = [build.communicate(timeout=180)[0] for build in builds]
            self.assertEqual([build.returncode for build in builds], [0] * len(builds), logs)
            return logs

        # Two workspaces that need one action at once run it once.
        one, two = (self.workspace(name, [slow]) for name in ('one', 'two'))
        self.assertEqual(len(ran(''.join(together(one, two)))), 1)
        self.assertEqual((one / 'result').readlink(), (two / 'result').readlink())
        # Later ones find the result, whatever they call it.
        other = self.workspace('other', [('//renamed', *slow[1:])])
        self.assertEqual(ran(self.cli('build', cwd=other)), [])
        # So does a checkout that gets back only the user cache.
        shutil.copytree(self.shared, self.work / 'restored/six', symlinks=True)
        fresh = self.workspace('fresh', [slow])
        self.assertEqual(ran(self.cli('build', cwd=fresh, env=dict(os.environ, XDG_CACHE_HOME=str(self.work / 'restored')))), [])
        self.assertEqual((fresh / 'result/text').read_text(), (one / 'result/text').read_text())
        self.assertTrue(str((fresh / 'result').readlink()).startswith(str(self.work / 'restored')))

        # Other actions do not disturb each other, even if their outputs are the same.
        tree = 'Build.tree("tree", "tree")'
        many = lambda who: [(f'//{who}{i}', 'runtime', f'mkdir -p tree/d; echo {who}{i} > text; for j in 1 2 3 4 5 6 7 8 9; do echo {i} > tree/d/$j; done', [text, tree]) for i in range(12)]
        logs = together(self.workspace('left', many('left')), self.workspace('right', many('right')))
        self.assertEqual([len(ran(log)) for log in logs], [12, 12])
        for who, log in zip(('left', 'right'), logs):
            made = dict(re.findall(r'^artifact //(\w+)/text: (.*)$', log, re.M))
            trees = dict(re.findall(r'^artifact //(\w+)/tree: (.*)$', log, re.M))
            for i in range(12):
                self.assertEqual(Path(made[f'{who}{i}']).read_text(), f'{who}{i}\n')
                self.assertEqual([(Path(trees[f'{who}{i}']) / 'd' / str(j)).read_text() for j in range(1, 10)], [f'{i}\n'] * 9)
        self.assertEqual(list((self.shared / 'work').iterdir()), [])

        # The workspace and the user cache can be on two file systems.
        if Path('/dev/shm').is_dir() and os.stat('/dev/shm').st_dev != os.stat(self.work).st_dev:
            with tempfile.TemporaryDirectory(dir='/dev/shm') as place:
                self.user_cache(Path(place) / 'cache')
                env = dict(os.environ, XDG_CACHE_HOME=f'{place}/cache')
                log = self.cli('build', cwd=self.workspace('across', many('across')), env=env)
                self.assertEqual(len(ran(log)), 12)

    def cache_server(self, wait=lambda: None, store=lambda: None):
        """A server that keeps results, whose archives `broken` can damage. It
        answers a request for one after `wait`, and takes one after `store`.
        `seen` has PEEK for the start of an archive. Those in `server.gone` have
        no more than that."""
        kept, seen, broken = {}, [], []

        class Handler(http.server.BaseHTTPRequestHandler):
            def answer(self, status, payload=b''):
                self.send_response(status)
                self.send_header('Content-Length', str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self):
                end = re.fullmatch(r'bytes=0-(\d*)', self.headers['Range'])[1]
                seen.append(('PEEK' if end else 'GET', self.path))
                wait()
                found = kept.get(self.path)
                if not end and self.path in server.gone:
                    found = None
                if found and broken:
                    found = broken[0](found)
                self.answer(206 if found else 404, found[:int(end) + 1] if found and end else found or b'')

            def do_PUT(self):
                seen.append(('PUT', self.path))
                store()
                if self.headers.get('Expect'):
                    self.send_response_only(100)
                    self.end_headers()
                kept[self.path] = self.rfile.read(int(self.headers['Content-Length']))
                self.answer(201)

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        server.gone = set()
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return f'http://127.0.0.1:{server.server_port}/s3cret', server, kept, seen, broken

    def test_cache_server(self):
        self.share_results()
        url, server, kept, seen, broken = self.cache_server()
        ran = lambda log: re.findall(r'^building (\S+)', log, re.M)
        tasks = [('//make', 'runtime', 'cat /proc/sys/kernel/random/uuid > text; echo run > tool; chmod +x tool; mkdir -p tree/d; echo x > tree/d/x; ln -s d/x tree/link',
                  ['Build.output("text", "text")', 'Build.output("tool", "tool")', 'Build.tree("tree", "tree")'])]
        machines = iter(range(100))

        def build(code=0, args=('build',), tasks=tasks, **extra):
            """Builds as a new machine, with a fresh checkout and user cache."""
            name = f'machine{next(machines)}'
            self.user_cache(self.work / 'caches' / name)
            repo = self.workspace(name, tasks)
            env = dict(os.environ, XDG_CACHE_HOME=str(self.work / 'caches' / name), SIX_CACHE_SERVER=url, **extra)
            env['http_proxy'] = 'http://127.0.0.1:1'
            return self.cli(*args, cwd=repo, env=env, code=code), repo

        log, first = build()
        self.assertEqual(ran(log), ['//make'])
        (path, archive), = kept.items()
        self.assertRegex(path, r'^/s3cret/actions/[0-9a-f]{64}$')
        # Another machine gets the same bytes, modes and links without running it.
        log, second = build()
        self.assertEqual(ran(log), [])
        self.assertEqual((second / 'result/text').read_text(), (first / 'result/text').read_text())
        self.assertTrue(os.access(second / 'result/tool', os.X_OK))
        self.assertFalse(os.access(second / 'result/text', os.X_OK))
        self.assertEqual((second / 'result/tree/link').readlink(), Path('d/x'))
        self.assertEqual([way for way, _ in seen], ['PEEK', 'PUT', 'PEEK'])
        # The machine keeps it, and does not ask again.
        env = dict(os.environ, XDG_CACHE_HOME=str(self.work / 'caches' / second.name), SIX_CACHE_SERVER=url)
        self.assertEqual(ran(self.cli('build', cwd=second, env=env)), [])
        self.assertEqual(len(seen), 3)

        # A damaged result costs a run and does not fail the build.
        def rewrite(data, name, change):
            whole = tarfile.open(fileobj=io.BytesIO(data))
            out = io.BytesIO()
            with tarfile.open(fileobj=out, mode='w:gz') as tar:
                for member in whole:
                    body = whole.extractfile(member).read() if member.isreg() else b''
                    if member.name == name:
                        body = change(body)
                        member.size = len(body)
                    tar.addfile(member, io.BytesIO(body) if member.isreg() else None)
            return out.getvalue()

        def huge(data):
            info = tarfile.TarInfo('outputs/text')
            info.size = 1 << 40
            return gzip.compress(info.tobuf())

        for damage in (lambda data: data[:len(data) // 2], lambda data: b'not an archive', huge,
                       lambda data: rewrite(data, 'outputs/text', lambda _: b'forged\n'),
                       lambda data: rewrite(data, 'record', lambda body: re.sub(rb'"key":"[^"]*"', b'"key":"%s"' % (b'0' * 64), body)),
                       lambda data: rewrite(data, 'record', lambda body: body.replace(b'"version":1', b'"version":2'))):
            broken[:] = [damage]
            log, repo = build()
            self.assertEqual(ran(log), ['//make'], log)
            self.assertIn('cannot use what the cache server has', log)
            self.assertNotIn('forged', (repo / 'result/text').read_text())
        broken.clear()
        # A failed action is not kept.
        before = len(kept)
        build(code=1, tasks=[('//fails', 'runtime', 'echo x > text; exit 1', ['Build.output("text", "text")'])])
        self.assertEqual(len(kept), before)

        # Where actions see the machine's own name, as in Docker, others can't rely on them.
        wrapper = self.work / 'bin/bwrap'
        wrapper.parent.mkdir()
        wrapper.write_text(f'#!/bin/bash\n[[ "$*" != *--hostname* ]] || exit 1\nexec {shutil.which("bwrap")} "$@"\n')
        wrapper.chmod(0o755)
        log, _ = build(tasks=[('//docker', 'runtime', 'echo x > text', ['Build.output("text", "text")'])], PATH=f'{wrapper.parent}:{os.environ["PATH"]}')
        self.assertEqual(ran(log), ['//docker'])
        self.assertEqual(len(kept), before)

        # A server that is gone costs one notice.
        server.shutdown()
        server.server_close()
        many = [(f'//t{i}', 'runtime', f'echo {i} > text{i}', [f'Build.output("text{i}", "text{i}")']) for i in range(4)]
        log, _ = build(tasks=many, SIX_JOBS='1')
        self.assertEqual(len(ran(log)), 4)
        self.assertEqual(log.count('does not answer'), 1)
        for wrong in ('https://127.0.0.1:1', 'http://example.com:80', 'http://127.0.0.1:0/', 'http://127.0.0.1:1/a?b', 'http://127.0.0.1:80@example.com/'):
            log = self.cli('build', cwd=first, env=dict(os.environ, SIX_CACHE_SERVER=wrong), code=1)
            self.assertIn('InvalidCacheServer', log)

    def test_cache_server_on_demand(self):
        self.share_results()
        # Large files come only once a tool or `result` needs them.
        data = random.Random(1).randbytes(200_000)
        files = {'/data': data}
        _, secure, origin, downloads = self.https(files)
        url, server, kept, seen, broken = self.cache_server()
        machines = iter(range(100))

        def build(*args, knob='a', code=0, brief=False, **extra):
            """Builds as a new machine, and returns the log, what ran, and which
            archives came whole."""
            repo = self.work / f'machine{next(machines)}'
            (repo / '.out').mkdir(parents=True)
            (repo / 'knob').write_text(knob)
            cache = self.work / 'caches' / repo.name
            self.user_cache(cache)
            (repo / 'plan.roc').write_text(textwrap.dedent("""\
                app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Ci
                import pf.Plan

                sh = |name, group, script, inputs| Build.task(name, group, Run({
                    toolchain: "node.lock", argv: ["/bin/sh", "-ec", script], env: [{ name: "PATH", value: "/bin" }], inputs, outputs: [Build.output("big", "big"), Build.output("dir", "dir")],
                }))
                make = |name, group, inputs| sh(name, group, "mkdir /tmp/out/dir; cat in* > /tmp/out/big; echo ${name} >> /tmp/out/big; cp /tmp/out/big /tmp/out/dir/leaf", inputs)

                data = Build.fetch({ name: "//data", group: "other", url: "ORIGIN/data", digest: Sha256("DIGEST"), unpack: File })
                one = data.and_then(|file| make("//one", "other", [Build.artifact(file, "source", "in")]))
                two = one.and_then(|built| make("//two", "other", [Build.artifact(built, "big", "in")]))
                side = one.and_then(|built| make("//side", "runtime", [Build.artifact(built, "big", "in")]))
                three = two.and_then(|built| make("//three", "runtime", [Build.artifact(built, "big", "in"), Build.source("knob", "in2")]))
                part = two.and_then(|built| make("//part", "part", [Build.artifact(built, "dir/leaf", "in")]))

                plan : Plan
                plan = { outputs: [side, three, part], workflows: [Ci.workflow("ci", { on: [Push("main")], jobs: [Ci.job("all", [side, three])] })] }
                """).replace('ORIGIN', origin).replace('DIGEST', hashlib.sha256(data).hexdigest()))
            seen.clear()
            downloads.clear()
            log = self.cli(*(args or ('build',)), cwd=repo, env=secure | dict(XDG_CACHE_HOME=str(cache), SIX_CACHE_SERVER=url, **extra), code=code, brief=brief)
            return log, re.findall(r'^building //(\S+)', log, re.M), sorted(names.get(path, path) for way, path in seen if way == 'GET'), repo

        names = {}
        _, ran, _, first = build()
        self.assertCountEqual(ran, ['one', 'two', 'side', 'three'])
        _, ran, _, _ = build('build', 'part')
        self.assertEqual(ran, ['part'])
        for path, archive in kept.items():
            text = tarfile.open(fileobj=io.BytesIO(archive)).extractfile('outputs/big').read()
            names[path] = text.rsplit(b'//', 1)[1].decode().strip()
        self.assertCountEqual(names.values(), ['one', 'two', 'side', 'three', 'part'])

        # Without changes, only what `result` links comes.
        log, ran, whole, repo = build()
        self.assertEqual((ran, whole, downloads), ([], ['side', 'three'], []), log)
        self.assertEqual(sorted(path.read_bytes() for path in repo.glob('result/**/big')), sorted(path.read_bytes() for path in first.glob('result/**/big')))
        # CI only has to know that it builds, and its events name no missing file.
        events = [json.loads(line) for line in build('ci', 'push', 'main', '--json')[0].splitlines()]
        self.assertEqual([way for way, _ in seen], ['PEEK'] * 4)
        self.assertEqual({(e['event'], tuple(e['outputs'])) for e in events if e['event'] in ('cached', 'finished')}, {('cached', ())})
        self.assertEqual((events[-1]['ran'], events[-1]['cached']), (0, 5))
        # A tool that runs brings what it reads, and nothing before that.
        before = dict(kept)

        def forget():
            """Leaves the server only what the first builds made."""
            for path in kept.keys() - before.keys():
                del kept[path]
            kept.update(before)

        for option in ([], ['--fail-fast']):
            log, ran, whole, _ = build('build', *option, knob='b')
            self.assertEqual((ran, whole, downloads), (['three'], ['side', 'two'], []), log)
            forget()
        # Six reads a part of an output to know what depends on it.
        log, ran, whole, _ = build('build', 'part')
        self.assertEqual((ran, whole, downloads), ([], ['part', 'two'], []), log)

        # Six runs what the server loses after the build relied on it.
        paths = {name: path for path, name in names.items()}
        for damage in (False, True):
            for lost in (['two'], ['one', 'two']):
                archives = [before[paths[name]] for name in lost]
                if damage:
                    broken[:] = [lambda archive: archive[:-5000] if archive in archives else archive]
                else:
                    server.gone = {paths[name] for name in lost}
                log, ran, whole, _ = build('build', knob='b')
                self.assertEqual((ran, downloads), ([*lost, 'three'], ['/data'] if 'one' in lost else []), log)
                self.assertEqual(whole, ['one', 'side', 'two'], log)
                self.assertIn('no longer has //two', log)
                broken.clear()
                server.gone = set()
                forget()
        # If that fails too, the build says what it could not run again.
        del files['/data']
        server.gone = {paths['one'], paths['two']}
        events = [json.loads(line) for line in build('build', '--json', knob='b', code=1, brief=True)[0].splitlines()]
        tasks = {e['id']: e['name'] for e in events if e['event'] == 'task'}
        self.assertEqual([(tasks[e['id']], tasks[e['needs']]) for e in events if e['event'] == 'skipped'], [('//one', '//data'), ('//two', '//data'), ('//three', '//data')])
        self.assertEqual(events[-1]['error'], 'BuildFailed')

    def test_cache_server_waits(self):
        # Four actions ask before the server answers any, though one runs at a time.
        together = threading.Barrier(4)
        url, *_ = self.cache_server(lambda: together.wait(60))
        repo = self.workspace('repo', [(f'//t{i}', 'runtime', f'echo {i} > text{i}; sleep 0.5; exit 1', [f'Build.output("text{i}", "text{i}")']) for i in range(4)])
        env = dict(os.environ, SIX_CACHE_SERVER=url, SIX_JOBS='1', SIX_DOWNLOADS='3')
        events = [json.loads(line) for line in self.cli('build', '--json', cwd=repo, env=env, code=1, brief=True).splitlines() if line.startswith('{')]
        self.assertFalse(together.broken)
        # The next can start just before Six reports that the last finished.
        starts, ends = ([e['time_ms'] for e in events if e['event'] == event] for event in ('started', 'finished'))
        self.assertEqual((len(starts), len(ends)), (4, 4))
        self.assertGreater(ends[-1] - starts[0], 1900)
        # Those that wait for their turn do not start after a failure.
        log = self.cli('build', '--fail-fast', cwd=repo, env=env, code=1)
        self.assertFalse(together.broken)
        self.assertEqual(log.count('building //t'), 1, log)
        self.assertIn('3 more did not start', log)

    def test_result_link(self):
        text, mark = 'Build.output("text", "text")', 'Build.output("mark", "mark")'
        nested = 'Build.output("bin/tool", "tool")'
        repo = self.workspace('repo', [
            ('//one', 'runtime', 'echo one > text', [text]),
            ('//two', 'two', 'echo two > text; echo mark > mark; echo tool > tool', [text, mark, nested]),
            ('//left', 'clash', 'echo left > text; echo mark > mark', [text, mark]),
            ('//right', 'clash', 'echo right > text', [text]),
            ('//same', 'same', 'echo one > text', [text]),
            ('//again', 'same', 'true; echo one > text', [text]),
            ('//broken', 'broken', 'exit 1', [text]),
        ])
        link, store = repo / 'result', str(self.shared / 'store')
        build = lambda *args, **options: self.cli('build', *args, cwd=repo, brief=True, **options)
        shown = lambda: {str(path.relative_to(link)): path.read_text() for path in link.rglob('*') if path.is_file()}

        self.assertRegex(build(), r'\n    result/text\n')
        self.assertEqual(shown(), {'text': 'one\n'})
        self.assertRegex(build('two', '--no-link'), rf'\n    {re.escape(store)}/\w+/text\n')
        self.assertEqual(shown(), {'text': 'one\n'})
        self.assertRegex(build('two'), r'\n    result/text\n    result/mark\n    result/bin/tool\n')
        self.assertEqual(shown(), {'text': 'two\n', 'mark': 'mark\n', 'bin/tool': 'tool\n'})
        self.assertTrue(str(link.readlink()).startswith(store))
        # A cleanup of the store can find every link.
        self.assertEqual([path.read_text() for path in (self.shared / 'roots').iterdir()], [str(link)])
        # Nothing replaces it but another build with outputs.
        build('broken', code=1)
        self.assertEqual(shown()['text'], 'two\n')

        # Outputs that share a name are left out, unless they are the same.
        log = build('clash')
        self.assertRegex(log, rf'not in result:\n  left  {re.escape(store)}/\w+/text\n  right  {re.escape(store)}/\w+/text\n')
        self.assertEqual(shown(), {'mark': 'mark\n'})
        self.assertNotIn('same name', build('same'))
        self.assertEqual(shown(), {'text': 'one\n'})
        events = [json.loads(line) for line in build('two', '--json').splitlines()]
        self.assertEqual({entry['name']: entry['path'] for entry in events[-1]['links']},
                         {name: f'result/{name}' for name in ('text', 'mark', 'bin/tool')})

        # What Six did not make stays, and the build still passes.
        link.unlink()
        for kind in ('file', 'directory', 'link'):
            if kind == 'file':
                link.write_text('mine')
            elif kind == 'directory':
                link.mkdir()
            else:
                (repo / 'elsewhere').mkdir()
                link.symlink_to('elsewhere')
            before = link.lstat()
            self.assertRegex(build(), rf'left that alone(?s:.*)\n    {re.escape(store)}/\w+/text\n')
            self.assertEqual((link.lstat().st_ino, link.lstat().st_mtime_ns), (before.st_ino, before.st_mtime_ns))
            link.rmdir() if kind == 'directory' else link.unlink()
        self.assertEqual(list((repo / 'elsewhere').iterdir()), [])

        # Another project's `result` is not part of a source that holds it.
        build()
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = { outputs: [Build.task("//list", "list", Capture({
                toolchain: "node.lock", argv: ["/bin/ls", "in"], env: [], inputs: [Build.source("repo/sub", "in")], output: "text",
            }))] }
            """))
        sub = repo / 'sub'
        sub.mkdir()
        (sub / 'kept').symlink_to('dangling')
        (sub / 'result').symlink_to(link.readlink())
        self.cli('build', 'list')
        self.assertEqual((self.work / 'result/text').read_text(), 'kept\n')
        (sub / 'result').unlink()
        self.assertIn('cache hit //list', self.cli('build', 'list'))
        (sub / 'result').symlink_to('dangling')
        self.cli('build', 'list')
        self.assertEqual((self.work / 'result/text').read_text(), 'kept\nresult\n')

    def names_host(self):
        # Docker's default system call filter lets no sandbox set its host name.
        return subprocess.run(['bwrap', '--unshare-all', '--ro-bind', '/', '/', '--hostname', 'localhost', 'true'], stderr=subprocess.DEVNULL).returncode == 0

    def share_results(self):
        """Lets Six share results on a machine where it otherwise would not, since
        its actions see the host name. Call this before copying `os.environ`, and
        only if no action looks at the name."""
        if self.names_host():
            return
        wrapper = self.work / 'sharing/bwrap'
        wrapper.parent.mkdir()
        wrapper.write_text(textwrap.dedent(f"""\
            #!/bin/bash
            args=()
            while (( $# )); do
              if [[ $1 == --hostname ]]; then shift 2; else args+=("$1"); shift; fi
            done
            exec {shutil.which('bwrap')} "${{args[@]}}"
            """))
        wrapper.chmod(0o755)
        patch = mock.patch.dict(os.environ, PATH=f'{wrapper.parent}:{os.environ["PATH"]}')
        patch.start()
        self.addCleanup(patch.stop)

    def test_same_identity(self):
        # An action sees nothing of who builds it, or where.
        (self.work / 'data').write_text('data')
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = { outputs: [Build.task("//who", "who", Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", "{ id -u; id -g; hostname; umask; stat -c %a data /tmp/work; } > /tmp/out/text"],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs: [Build.source("data", "data")],
                outputs: [Build.output("text", "text")],
            }))] }
            """))
        host = 'localhost' if self.names_host() else os.uname().nodename
        for umask in (0o077, 0o002):
            shutil.rmtree(self.out)
            self.out.mkdir()
            for name in ('actions', 'store'):
                shutil.rmtree(self.shared / name, ignore_errors=True)
            log = subprocess.run([SIX, 'build', 'who', '-v'], cwd=self.work, umask=umask, capture_output=True, text=True, timeout=180)
            self.assertEqual(log.returncode, 0, log.stdout + log.stderr)
            built, = (self.shared / 'store').glob('*/text')
            self.assertEqual(built.read_text().split(), ['1000', '1000', host, '0022', '644', '755'])
        # The caller's umask still keeps others out.
        shutil.rmtree(self.out)
        # A bad job limit stops Six once it has made both directories.
        env = dict(os.environ, XDG_CACHE_HOME=str(self.work / 'fresh'), SIX_JOBS='0')
        subprocess.run([SIX, 'build'], cwd=self.work, umask=0o077, env=env, capture_output=True, timeout=180)
        for place in (self.out, self.work / 'fresh/six'):
            self.assertEqual(place.stat().st_mode & 0o777, 0o700)

    def test_demo_groups(self):
        self.serve()
        log = self.cli('build', 'test')
        report = self.work / log.split('artifact //app:test/test.txt: ')[1].splitlines()[0]
        self.assertIn('ok: six-demo', report.read_text())
        self.assertIn('cache hit //app:test', self.cli('build', 'test'))
        log = self.cli('build', 'docs')
        self.assertIn('cache hit //app:server', log)
        docs = self.work / log.split('artifact //app:docs/README.md: ')[1].splitlines()[0]
        self.assertIn('    HELLO FROM A DECLARED SOURCE INPUT', docs.read_text())
        self.assertIn('cache hit //app:docs', self.cli('build', 'docs'))
        (self.work / 'demo/src/main.rs').write_text('fn main() { println!("wrong"); }\n')
        self.assertIn('unexpected demo output', self.cli('build', 'test', code=1))
        self.assertEqual(list((self.shared / 'store').glob('*/test.txt')), [report])
        log = self.cli('build', 'docs')
        changed = self.work / log.split('artifact //app:docs/README.md: ')[1].splitlines()[0]
        self.assertIn('    wrong', changed.read_text())

    def test_cargo_crates(self):
        self.reuse_oils()
        app = self.work / 'examples/cargo/app/Cargo.toml'
        lock = self.work / 'examples/cargo/Cargo.lock'
        crates = lambda log, verb: sorted(re.findall(rf'{verb} //cargo:(\w+)@', log))

        binary = lambda log: self.work / log.split('artifact //cargo:app@0.1.0/app/app: ')[1].splitlines()[0]
        run = lambda log: subprocess.check_output([binary(log)], text=True)

        first = self.cli('build', 'crates')
        self.assertEqual(crates(first, 'building'), ['app', 'formal', 'itoa', 'words'])
        self.assertNotIn('casual', first)
        warm = self.cli('build', 'crates')
        self.assertNotIn('building //', warm)
        # Three of them are for the shell that runs Cargo's scripts.
        self.assertEqual(warm.count('cache hit '), 15)
        self.assertEqual(run(warm), 'Good evening, Six! (3 letters)\n')

        # Without a network, the verified crate rebuilds everything else.
        curl = self.work / 'bin/curl'
        curl.parent.mkdir()
        curl.write_text('#!/bin/sh\nexit 7\n')
        curl.chmod(0o755)
        offline = dict(os.environ, PATH=f"{curl.parent}:{os.environ['PATH']}")
        shutil.rmtree(self.shared / 'store')
        self.reuse_oils()
        log = self.cli('build', 'crates', env=offline)
        self.assertIn('cache hit //crates.io:itoa@1.0.5', log)
        self.assertEqual(crates(log, 'building'), ['app', 'formal', 'itoa', 'words'])
        self.assertEqual(run(self.cli('build', 'crates', env=offline)), 'Good evening, Six! (3 letters)\n')
        shutil.rmtree(self.shared / 'sources')
        self.assertIn('SourceFetchFailed', self.cli('build', 'crates', env=offline, code=1))

        # Cargo plans from manifests and file names, so the code of an unselected crate changes nothing.
        casual = self.work / 'examples/cargo/casual/src/lib.rs'
        casual.write_text(casual.read_text().replace('Hey', 'Hiya'))
        self.assertNotIn('building //', self.cli('build', 'crates'))

        # The discovered dependency decides what runs; the shared crate stays cached.
        manifest, locked = app.read_text(), lock.read_text()
        app.write_text(manifest.replace('formal', 'casual'))
        lock.write_text(locked.replace(' "formal",', ' "casual",'))
        log = self.cli('build', 'crates')
        self.assertEqual(crates(log, 'building'), ['app', 'casual'])
        self.assertEqual(crates(log, 'cache hit'), ['itoa', 'words'])
        self.assertNotIn('formal', log)
        self.assertEqual(run(self.cli('build', 'crates')), 'Hiya, Six! (3 letters)\n')
        app.write_text(manifest)
        lock.write_text(locked)
        self.assertNotIn('building //cargo:app@', self.cli('build', 'crates'))

        for wrong, reason in [(re.sub('checksum = ".*"', f'checksum = "{"0" * 64}"', locked), 'SourceChecksumMismatch'),
                              (locked.replace('source = "registry+', 'source = "git+'), 'itoa is not a crates.io package')]:
            lock.write_text(wrong)
            self.assertIn(reason, self.cli('build', 'crates', code=1))
        lock.write_text(locked)
        workspace = self.work / 'examples/cargo/Cargo.toml'
        size = lambda log: binary(log).stat().st_size
        self.cli('build', 'crates')
        separate = size(self.cli('build', 'crates'))
        workspace.write_text(workspace.read_text() + '[profile.release]\nlto = true\n')
        self.cli('build', 'crates')
        together = self.cli('build', 'crates')
        self.assertEqual(run(together), 'Good evening, Six! (3 letters)\n')
        self.assertLess(size(together), separate * 0.9)

    def test_cargo_android(self):
        self.reuse_oils()
        # C that a script compiles, for each CPU, in one plan. The macros and
        # scripts themselves run here, and both libraries share them.
        repo = self.work / 'droid'
        files = {
            'Cargo.toml': """\
                [package]
                name = "droid"
                version = "0.1.0"
                edition = "2024"

                [lib]
                crate-type = ["cdylib", "staticlib"]

                [dependencies]
                backtrace = "=0.3.69"

                [build-dependencies]
                cc = "1"

                [profile.release]
                lto = "thin"
                strip = "debuginfo"
                """,
            'Cargo.lock': """\
                # This file is automatically @generated by Cargo.
                # It is not intended for manual editing.
                version = 4

                [[package]]
                name = "addr2line"
                version = "0.21.0"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "8a30b2e23b9e17a9f90641c7ab1549cd9b44f296d3ccbf309d2863cfe398a0cb"
                dependencies = [
                 "gimli",
                ]

                [[package]]
                name = "adler"
                version = "1.0.2"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "f26201604c87b1e01bd3d98f8d5d9a8fcbb815e8cedb41ffccbeb4bf593a35fe"

                [[package]]
                name = "backtrace"
                version = "0.3.69"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "2089b7e3f35b9dd2d0ed921ead4f6d318c27680d4a5bd167b3ee120edb105837"
                dependencies = [
                 "addr2line",
                 "cc",
                 "cfg-if",
                 "libc",
                 "miniz_oxide",
                 "object",
                 "rustc-demangle",
                ]

                [[package]]
                name = "cc"
                version = "1.12.0"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "95e45cf2980b2d467be49a9ed942c9179b701063a7ca3d037de7ee9bd67f8d66"
                dependencies = [
                 "find-msvc-tools",
                 "shlex",
                ]

                [[package]]
                name = "cfg-if"
                version = "1.0.0"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd"

                [[package]]
                name = "droid"
                version = "0.1.0"
                dependencies = [
                 "backtrace",
                 "cc",
                ]

                [[package]]
                name = "find-msvc-tools"
                version = "0.1.16"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "3e44f110d1777dc6559a51e7d45083945ded4f1bf3305494350f693b6d20b9c8"

                [[package]]
                name = "gimli"
                version = "0.28.1"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "4271d37baee1b8c7e4b708028c57d816cf9d2434acb33a549475f78c181f6253"

                [[package]]
                name = "libc"
                version = "0.2.191"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "65cd87c9a6d60536580b316ad985726104730a5151c99845f2490428ef91240a"

                [[package]]
                name = "memchr"
                version = "2.6.4"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "f665ee40bc4a3c5590afb1e9677db74a508659dfd71e126420da8274909a0167"

                [[package]]
                name = "miniz_oxide"
                version = "0.7.1"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "e7810e0be55b428ada41041c41f32c9f1a42817901b4ccf45fa3d4b6561e74c7"
                dependencies = [
                 "adler",
                ]

                [[package]]
                name = "object"
                version = "0.32.1"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "9cf5f9dd3933bd50a9e1f149ec995f39ae2c496d31fd772c1fd45ebc27e902b0"
                dependencies = [
                 "memchr",
                ]

                [[package]]
                name = "rustc-demangle"
                version = "0.1.23"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "d626bb9dae77e28219937af045c257c28bfd3f69333c512553507f5f9798cb76"

                [[package]]
                name = "shlex"
                version = "2.0.1"
                source = "registry+https://github.com/rust-lang/crates.io-index"
                checksum = "f8fadd59c855ef2080decdef8ff161eb6661b86933c9d82e5ba29dc602a55aba"
                """,
            'build.rs': """\
                fn main() {
                    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
                    println!("cargo::rustc-env=BUILT_FOR={os} on {}", std::env::consts::OS);
                    println!("cargo::rustc-cdylib-link-arg=-soname=libdroid.so");
                    if os == "android" { println!("cargo::rustc-link-lib=log"); }
                    cc::Build::new().file("src/twice.c").compile("twice");
                }
                """,
            'src/twice.c': """\
                #include <stdlib.h>
                #ifdef __ANDROID__
                #include <android/log.h>
                #endif
                int twice(int x) {
                    char *p = malloc(4);
                    free(p);
                #ifdef __ANDROID__
                    __android_log_print(ANDROID_LOG_INFO, "droid", "twice at API %d", __ANDROID_API__);
                #endif
                    return 2 * x;
                }
                """,
            'src/lib.rs': """\
                unsafe extern "C" { fn twice(x: i32) -> i32; }

                #[unsafe(no_mangle)]
                pub extern "C" fn four() -> i32 {
                    println!("{} {:?}", env!("BUILT_FOR"), backtrace::Backtrace::new());
                    unsafe { twice(2) }
                }
                """,
            'plan.roc': """\
                app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Cargo
                import pf.Plan

                ndk = { release: "r28c", sha256: "dfb20d396df28ca02a8c708314b814a4d961dc9074f9a161932746f815aa552f" }

                shared = |cpu, name| Build.target(
                	{ name: "//${name}", group: "android", outputs: ["library"] },
                	Cargo.android({ name: "//droid", root: "", sources: ["src", "build.rs"], member: "droid", features: [], cpu, api: 24, ndk }).and_then(|graph| Cargo.compile(graph.root)),
                )

                plan : Plan
                plan = { outputs: [shared(Arm64, "arm64"), shared(X64, "x64")] }
                """,
        }
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(textwrap.dedent(text))
        log = self.cli('build', 'android', cwd=repo)
        for cpu, machine in [('aarch64', 183), ('x86_64', 62)]:
            path = log.split(f'artifact //cargo:{cpu}-linux-android:droid@0.1.0/libdroid.so:chosen/library: ')[1].splitlines()[0]
            library = (repo / path / 'libdroid.so').read_bytes()
            self.assertEqual((library[:4], int.from_bytes(library[18:20], 'little')), (b'\x7fELF', machine))
            for text in [b'\0four\0', b'\0__android_log_print\0', b'\0liblog.so\0', b'\0libdroid.so\0', b'android on linux']:
                self.assertIn(text, library)
            # backtrace finds a C file beside its script, and asks for the API level.
            path = log.split(f'artifact //cargo:{cpu}-linux-android:backtrace@0.3.69/build-script-run/directives: ')[1].splitlines()[0]
            self.assertIn('cargo:rustc-cfg=feature="dl_iterate_phdr"', (repo / path).read_text())
        self.assertEqual(sum(f'{kind} //cargo:{cpu}-linux-android:host:cc@1.12.0' in log for kind in ['building', 'cache hit'] for cpu in ['aarch64', 'x86_64']), 2)
        self.assertNotIn('building //', self.cli('build', 'android', cwd=repo))
        (repo / 'Cargo.toml').write_text((repo / 'Cargo.toml').read_text().replace('"cdylib", ', ''))
        self.assertIn('the library needs the crate type cdylib', self.cli('build', 'android', cwd=repo, code=1))

    def test_cargo_scripts(self):
        self.reuse_oils()
        def crate(name, files, manifest=''):
            root = self.work / 'ws' / name
            (root / 'src').mkdir(parents=True)
            (root / 'Cargo.toml').write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n{manifest}')
            for path, text in files.items():
                (root / path).write_text(textwrap.dedent(text))

        # `level` is built twice: for app, and unoptimized for the macro.
        crate('level', {'build.rs': 'fn main() { println!("cargo::rustc-env=LEVEL={}", std::env::var("OPT_LEVEL").unwrap()); }',
                        'src/lib.rs': 'pub const LEVEL: &str = env!("LEVEL");'}, 'description = "says \\"level\\""\n')
        crate('shout', {'src/lib.rs': """
            use proc_macro::TokenStream;
            #[proc_macro]
            pub fn shout(_: TokenStream) -> TokenStream { format!("\\"macro {}\\"", level::LEVEL).parse().unwrap() }
            """}, '[lib]\nproc-macro = true\n[dependencies]\nlevel = { path = "../level" }\n')
        # Native libraries that the script builds in OUT_DIR, one of C and C++ with
        # the flags that the cc crate would pass. It names a header of its own.
        crate('native', {'native.h': 'extern "C" int twice(int x);', 'twice.c': 'int twice(int x) { return x * 2; }',
                         'loud.cc': """
            #include <string>
            #include "native.h"
            extern "C" int loud(int x) { try { throw std::to_string(twice(x)); } catch (const std::string &text) { return text.size(); } }
            """,
                         'triple.rs': '#![no_std] #[no_mangle] pub extern "C" fn triple(x: i32) -> i32 { x.wrapping_mul(3) }',
                         'build.rs': """
            use std::{env, fs, process::Command};
            fn main() {
                let out = env::var("OUT_DIR").unwrap();
                fs::create_dir(format!("{out}/include")).unwrap();
                fs::write(format!("{out}/include/note.txt"), "shared").unwrap();
                let library = format!("{out}/libtriple.a");
                let target = format!("--target={}", env::var("TARGET").unwrap());
                let rustc = Command::new(env::var("RUSTC").unwrap()).args([&target, "--crate-type=rlib", "triple.rs", "-o", &library]).status();
                assert!(rustc.unwrap().success());
                let run = |tool: &str, args: &[&str]| assert!(Command::new(env::var(tool).unwrap()).args(args).status().unwrap().success());
                run("CC", &[&target, "-c", "twice.c", "-o", &format!("{out}/twice.o")]);
                run("CXX", &[&target, "-c", "loud.cc", "-o", &format!("{out}/loud.o")]);
                run("AR", &["crs", &format!("{out}/libloud.a"), &format!("{out}/twice.o"), &format!("{out}/loud.o")]);
                println!("cargo:rustc-link-search=native={out}\\ncargo:rustc-link-lib=static=triple\\ncargo:include-dir={out}/include");
                println!("cargo:rustc-link-lib=static=loud\\ncargo:rustc-link-lib={}", env::var("CXXSTDLIB").unwrap());
                println!("cargo::metadata=header={}/native.h", env::var("CARGO_MANIFEST_DIR").unwrap());
            }
            """, 'src/lib.rs': """
            extern "C" { fn triple(x: i32) -> i32; fn loud(x: i32) -> i32; }
            pub fn go(x: i32) -> i32 { unsafe { triple(x) * 10 + loud(700) } }
            """}, 'links = "six-native"\n')
        crate('app', {'build.rs': """
            use std::{env, fs};
            fn main() {
                let note = fs::read_to_string(env::var("DEP_SIX_NATIVE_INCLUDE_DIR").unwrap() + "/note.txt").unwrap();
                let note = format!("pub const NOTE: &str = \\"{note} {}\\";", env::var("CARGO_CFG_TARGET_ENV").unwrap());
                let out = env::var("OUT_DIR").unwrap();
                fs::write(format!("{out}/note.rs"), note).unwrap();
                std::os::unix::fs::symlink(env::var("DEP_SIX_NATIVE_HEADER").unwrap(), format!("{out}/native.h")).unwrap();
                println!("cargo::rustc-check-cfg=cfg(told)\\ncargo::rustc-cfg=told");
            }
            """, 'src/main.rs': """
            include!(concat!(env!("OUT_DIR"), "/note.rs"));
            const _: &str = include_str!(concat!(env!("OUT_DIR"), "/native.h"));
            fn main() { println!("{} {} {} {} {}", level::LEVEL, shout::shout!(), native::go(14), NOTE, cfg!(told)); }
            """}, '[dependencies]\nlevel = { path = "../level" }\nshout = { path = "../shout" }\nnative = { path = "../native" }\n')
        names = ['app', 'level', 'native', 'shout']
        needs = {'app': names[1:], 'shout': ['level']}
        (self.work / 'ws/Cargo.toml').write_text(f'[workspace]\nmembers = {names}\n')
        (self.work / 'ws/Cargo.lock').write_text('version = 3\n' + ''.join(
            f'\n[[package]]\nname = "{name}"\nversion = "0.1.0"\n' +
            (f'dependencies = [\n{"".join(f""" "{need}",{chr(10)}""" for need in needs[name])}]\n' if name in needs else '') for name in names))
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Cargo
            import pf.Plan

            workspace : Cargo.Workspace
            workspace = { name: "//app", root: "ws", sources: ["app", "level", "native", "shout"], member: "app", binary: "app", features: [] }

            program = |name, libc| Build.target({ name: "//${name}", group: name, outputs: ["app"] }, Cargo.unit_graph({ ..workspace, name: "//${name}", libc }).and_then(|graph| Cargo.compile(graph.root)))

            plan : Plan
            plan = { outputs: [program("app", Glibc), program("static", Musl)] }
            """))
        binary = '//cargo:app@0.1.0/app:chosen'
        log = self.cli('build', 'app')
        built = self.work / log.split(f'artifact {binary}/app: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([built], text=True), '3 macro 0 424 shared gnu true\n')
        self.assertIn(b'/lib64/ld-linux-x86-64.so.2', built.read_bytes())
        # With musl, the program holds its C library. Its macro and its scripts
        # still run on glibc, as rustc does.
        log = self.cli('build', 'static')
        held = self.work / log.split('artifact //cargo:x86_64-unknown-linux-musl:app@0.1.0/app:chosen/app: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([held], text=True), '3 macro 0 424 shared musl true\n')
        self.assertNotIn(b'ld-linux', held.read_bytes())
        self.assertNotIn(b'ld-musl', held.read_bytes())
        self.assertNotIn('building //', self.cli('build', 'app'))
        shutil.rmtree(self.shared / 'actions')
        self.assertRegex(self.cli('build', 'app', brief=True), r'(?m)^  cargo:app@0\.1\.0/app  \d')

        # For another target, what runs during the build is still for this machine.
        log = self.cli('build', 'app', '--target', 'arm64-linux')
        self.assertEqual(self.machine(re.search(r'^artifact .*/app: (.*/app)$', log, re.M)[1]), 183)
        self.assertNotIn('host:level@0.1.0:chosen (', log)
        self.assertIn('Six cannot build Rust for Windows', self.cli('build', 'app', '--target', 'x64-windows', code=1))
        self.assertNotIn('building //', self.cli('build', 'app'))

        # Only what a script says and writes reaches the crates that depend on it.
        script = self.work / 'ws/level/build.rs'
        script.write_text(script.read_text() + '// edited\n')
        log = self.cli('build', 'app')
        self.assertIn('building //cargo:level@0.1.0/build-script-run', log)
        self.assertIn(f'cache hit {binary}', log)
        script.write_text(script.read_text().replace('LEVEL={}', 'LEVEL=O{}'))
        log = self.cli('build', 'app')
        built = self.work / log.split(f'artifact {binary}/app: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([built], text=True), 'O3 macro O0 424 shared gnu true\n')
        script.write_text('fn main() { panic!("no compiler here"); }')
        self.assertIn('no compiler here', self.cli('build', 'app', code=1))

    def test_cargo_checks(self):
        self.reuse_oils()
        root = self.work / 'pkg'
        locked = (self.work / 'examples/cargo/Cargo.lock').read_text()
        itoa = re.search(r'\[\[package\]\]\nname = "itoa"\n(?:.+\n)+', locked).group()
        for path, text in {
            'Cargo.toml': """
                [package]
                name = "sum"
                version = "0.1.0"
                edition = "2021"
                [dependencies]
                itoa = "1"
                # Six finds this crate, and the one that it uses.
                [dev-dependencies]
                cases = { version = "0.1", path = "../vendor/cases" } # not { path = "gone" }
                """,
            'Cargo.lock': 'version = 3\n\n[[package]]\nname = "cases"\nversion = "0.1.0"\ndependencies = [\n "one",\n]\n\n' + itoa +
                          '\n[[package]]\nname = "one"\nversion = "0.1.0"\n' +
                          '\n[[package]]\nname = "sum"\nversion = "0.1.0"\ndependencies = [\n "cases",\n "itoa",\n]\n',
            'src/lib.rs': """
                /// ```
                /// assert_eq!(sum::show(2, 3), "5");
                /// ```
                pub fn show(a: i32, b: i32) -> String {
                    itoa::Buffer::new().format(a + b).to_string()
                }

                #[cfg(test)]
                mod tests {
                    #[test]
                    fn adds() {
                        let debug = cfg!(debug_assertions);
                        assert!(debug);
                        assert_eq!(super::show(cases::ONE, 1), "2");
                        assert_eq!(super::show(3, 4), include_str!("../../notes/seven.md"));
                    }
                }
                """,
            'examples/hello.rs': 'fn main() {\n    println!("{}", sum::show(1, 1));\n}\n',
            'tests/file.rs': """
                #[test]
                fn reads() {
                    let text = std::fs::read_to_string("tests/file.txt").unwrap();
                    assert_eq!(text, sum::show(20, 22));
                    std::net::TcpListener::bind("127.0.0.1:0").unwrap();
                }
                """,
            'tests/file.txt': '42',
            '../notes/seven.md': '7',
            '../vendor/cases/Cargo.toml': '[package]\nname = "cases"\nversion = "0.1.0"\nedition = "2021"\n[dependencies.one]\npath = "../one"\n',
            '../vendor/cases/src/lib.rs': 'pub use one::ONE;\n',
            '../vendor/one/Cargo.toml': '[package]\nname = "one"\nversion = "0.1.0"\nedition = "2021"\n',
            '../vendor/one/src/lib.rs': 'pub const ONE: i32 = 1;\n',
            # Only the second member asks for the first one's feature.
            '../two/Cargo.toml': '[workspace]\nmembers = ["a", "b"]\nresolver = "2"\n',
            '../two/Cargo.lock': 'version = 3\n\n[[package]]\nname = "a"\nversion = "0.1.0"\n\n[[package]]\nname = "b"\nversion = "0.1.0"\ndependencies = [\n "a",\n]\n',
            '../two/a/Cargo.toml': '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n[features]\nextra = []\n',
            '../two/a/src/lib.rs': '#[test]\nfn extra() {\n    assert!(cfg!(feature = "extra"));\n}\n',
            '../two/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\na = { path = "../a", features = ["extra"] }\n',
            '../two/b/src/lib.rs': '',
        }.items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(textwrap.dedent(text).lstrip('\n'))
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Cargo
            import pf.Ci
            import pf.Plan

            sum : Cargo.Member
            sum = { name: "//sum", root: "pkg", sources: ["src", "examples", "tests", "../notes/seven.md"], member: "sum", features: [] }

            first : Cargo.Member
            first = { name: "//first", root: "two", sources: ["a", "b"], member: "a", features: [] }

            check = |group, build| Build.target({ name: "//${group}", group, outputs: [] }, build)

            plan : Plan
            plan = {
                outputs: [check("alone", Cargo.test(first)), check("shared", Cargo.test({ ..first, name: "//shared", settings: ["resolver.feature-unification=\\"workspace\\""] })), check("test", Cargo.test(sum)), check("three", Cargo.test_with(sum, { threads: 3 })), check("clippy", Cargo.clippy(sum)), check("format", Cargo.format(sum)), check("musl", Cargo.test({ ..sum, name: "//musl", libc: Musl })), check("musl-clippy", Cargo.clippy({ ..sum, name: "//musl", libc: Musl })), check("plain", Cargo.test({ ..sum, name: "//plain", settings: ["profile.dev.debug-assertions=false"] }))],
                workflows: [Ci.workflow("ci", { on: [], jobs: [Cargo.ci_defaults(sum)] })],
            }
            """))
        ran = lambda log: sorted(re.findall('building //cargo:sum@0.1.0/(\\S+)', log))
        log = self.cli('build', 'test')
        self.assertEqual(ran(log), ['doctest', 'example/hello', 'test/lib/sum', 'test/lib/sum/run', 'test/test/file', 'test/test/file/run'])
        for test in ['test/lib/sum/run', 'test/test/file/run', 'doctest']:
            store = self.work / log.split(f'artifact //cargo:sum@0.1.0/{test}/log: ')[1].splitlines()[0]
            self.assertIn('test result: \x1b[32mok\x1b[', store.read_text())
        # With musl, the same tests are programs that hold their C library.
        held = lambda log: sorted(re.findall('building //cargo:x86_64-unknown-linux-musl:sum@0.1.0/(\\S+)', log))
        log = self.cli('build', 'musl')
        self.assertEqual(held(log), ['doctest', 'example/hello', 'test/lib/sum', 'test/lib/sum/run', 'test/test/file', 'test/test/file/run'])
        for test in ['test/lib/sum/run', 'doctest']:
            store = self.work / log.split(f'artifact //cargo:x86_64-unknown-linux-musl:sum@0.1.0/{test}/log: ')[1].splitlines()[0]
            self.assertIn('test result: \x1b[32mok\x1b[', store.read_text())
        self.assertEqual(held(self.cli('build', 'musl-clippy')), ['clippy', 'example/hello/clippy', 'test/lib/sum/clippy', 'test/test/file/clippy'])
        # A setting changes Cargo's plan, here so that the test's own check fails.
        self.assertIn('assertion failed: debug', self.cli('build', 'plain', code=1))
        # A member gets the features that the rest of its workspace asks of it only if a setting says so.
        self.assertIn('assertion failed: cfg!(feature = "extra")', self.cli('build', 'alone', code=1))
        self.cli('build', 'shared')
        # Lints use the libraries that the tests built, and no others.
        self.assertEqual(ran(self.cli('build', 'clippy')), ['clippy', 'example/hello/clippy', 'test/lib/sum/clippy', 'test/test/file/clippy'])
        self.cli('build', 'format')
        # The job of all checks only has the library's own build left to do.
        self.assertEqual(ran(self.cli('build', 'ci/sum')), [])
        for group in ['test', 'clippy', 'format', 'ci']:
            self.assertNotIn('building //', self.cli('build', group))

        (root / 'tests/file.txt').write_text('43')
        log = self.cli('build', 'test', code=1)
        self.assertIn('test/test/file/run', ran(log))
        self.assertNotIn('building //cargo:cases@', log)
        # Cargo plans from manifests and file names, so not again for this.
        self.assertNotIn('building //sum:', log)
        self.assertIn('assertion `left == right` failed', log)
        (root / 'tests/file.txt').write_text('42')

        # The package sees listed files that no crate holds. Its dependencies do not.
        (root / '../notes/seven.md').write_text('8')
        log = self.cli('build', 'test', code=1)
        self.assertIn('test/lib/sum/run', ran(log))
        self.assertNotIn('building //cargo:cases@', log)
        self.assertIn('assertion `left == right` failed', log)
        (root / '../notes/seven.md').write_text('7')

        source = root / 'src/lib.rs'
        text = source.read_text()
        source.write_text(text.replace('"5"', '"6"'))
        self.assertIn('src/lib.rs - show (line 1) ... FAILED', self.cli('build', 'test', code=1))
        # Tools print colors, which CI shows and other plain text leaves out.
        log = self.cli('build', 'test', code=1, brief=True, env=dict(os.environ, NO_COLOR='', GITHUB_ACTIONS='true'))
        self.assertIn('src/lib.rs - show (line 1) ... \x1b[31mFAILED\x1b[', log)
        # A component has one color, whatever the step does.
        self.assertEqual(len(set(re.findall(r'\x1b\[90mcargo\x1b\[0m\x1b\[90m:\x1b\[0m\x1b\[1m(\x1b\[\d+m)sum\x1b\[0m\x1b\[90m@\x1b\[0m\x1b\[33m0\.1\.0\x1b\[0m\x1b\[90m/', log))), 1, log)
        log = self.cli('build', 'test', code=1, brief=True)
        self.assertIn('src/lib.rs - show (line 1) ... FAILED\n', log)
        self.assertNotIn('\x1b', log)
        # Clippy denies this one by default, and rustc does not know it.
        source.write_text(text + '\npub fn same(x: i32) -> bool {\n    x == x\n}\n')
        self.cli('build', 'format')
        self.assertIn('clippy::eq_op', self.cli('build', 'clippy', code=1))
        # A warning fails too, unless the manifest allows the lint.
        manifest = root / 'Cargo.toml'
        source.write_text(re.sub(r'(itoa.*)', r'return \1;', text, count=1))
        self.cli('build', 'format')
        self.assertIn('error: unneeded `return` statement', self.cli('build', 'clippy', code=1))
        before = manifest.read_text()
        manifest.write_text(before + '[lints.clippy]\nneedless_return = "allow"\n')
        self.cli('build', 'clippy')
        manifest.write_text(before)
        source.write_text(text)
        manifest.write_text(manifest.read_text() + '[lints.clippy]\nunwrap_used = "deny"\n')
        log = self.cli('build', 'clippy', code=1)
        self.assertIn('error: used `unwrap()` on a `Result` value', log)
        self.assertIn('pkg/tests/file.rs:3', log)
        source.write_text(text.replace('a + b', 'a+b'))
        self.assertIn('format(a + b)', self.cli('build', 'format', code=1))

        # Only `test_with` chooses how many tests run at once.
        manifest.write_text(before)
        source.write_text(text.replace('/// assert', '/// assert_eq!(std::env::var("RUST_TEST_THREADS").unwrap(), "3");\n/// assert'))
        file = root / 'tests/file.rs'
        file.write_text(file.read_text().replace('fn reads() {', 'fn reads() {\n    assert_eq!(std::env::var("RUST_TEST_THREADS").unwrap(), "3");'))
        self.cli('build', 'three')
        log = self.cli('build', 'test', code=1)
        self.assertIn('src/lib.rs - show (line 1) ... FAILED', log)
        self.assertIn('test reads ... FAILED', log)

        # rustc reuses its work on the workspace's members, but not in CI.
        states = lambda: {path.name.rsplit('-', 1)[0] for path in (self.shared / 'incremental').glob('*/*')}
        self.assertEqual(states(), {'sum', 'hello', 'file', 'a'})
        shutil.rmtree(self.shared / 'incremental')
        source.write_text(source.read_text() + '\npub fn more() {}\n')
        self.assertIn('building //cargo:sum@0.1.0 ', self.cli('build', 'three', env=dict(os.environ, CI='true')))
        self.assertFalse((self.shared / 'incremental').exists())

    def test_reused_state(self):
        self.share_results()
        url, _, kept, _, _ = self.cache_server()
        repo = self.work / 'repo'
        repo.mkdir()
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = {
                outputs: [
                    Build.task(
                        "//again",
                        "runtime",
                        RunAgain({
                            state: "again",
                            again: ["${Build.state_path}/runs"],
                            toolchain: "node.lock",
                            argv: ["/bin/sh", "-c", "[ ! -d /tmp/state ] || echo run >>/tmp/state/runs; cat in \\"\\$@\\" >/tmp/out/text", "sh"],
                            env: [],
                            inputs: [Build.source("in", "in")],
                            outputs: [Build.output("text", "text")],
                        }),
                    ),
                ],
            }
            """))

        def build(text, **extra):
            """What the action made, and whether it ran."""
            (repo / 'in').write_text(text + '\n')
            log = self.cli('build', cwd=repo, env=dict(os.environ, **extra))
            return (repo / 'result/text').read_text().split(), 'building //again' in log

        self.assertEqual(build('a'), (['a', 'run'], True))
        self.assertEqual(build('b'), (['b', 'run', 'run'], True))
        self.assertEqual(build('a'), (['a', 'run'], False))
        # What depends on earlier builds is not for others.
        self.assertEqual(build('a', CI='true'), (['a'], True))
        self.assertEqual(build('b', SIX_CACHE_SERVER=url), (['b'], True))
        self.assertEqual(len(kept), 1)
        build('c')
        # A result that others can rely on comes first here too.
        self.assertEqual(build('b'), (['b'], False))
        self.assertEqual(build('d'), (['d'] + ['run'] * 4, True))
        # Another repository could have put anything in its state.
        other = self.work / 'other'
        other.mkdir()
        for name in ('plan.roc', 'in'):
            shutil.copy(repo / name, other)
        self.cli('build', cwd=other)
        self.assertEqual((other / 'result/text').read_text(), 'd\nrun\n')

    def test_zig(self):
        for path, text in {
            'main.zig': """
                const std = @import("std");
                const words = @import("words/words.zig");
                extern fn twice(x: c_int) c_int;
                extern fn half(x: c_int) c_int;
                pub fn main() void {
                    std.debug.print("{s} {d} {d}\\n", .{ words.hello, twice(21), half(14) });
                }
                """,
            'words/words.zig': 'pub const hello = "hello";',
            'half.zig': 'export fn half(x: c_int) c_int { return @divTrunc(x, 2); }',
            'twice.c': 'int twice(int x) { return x * 2; }',
        }.items():
            (self.work / 'zig' / path).parent.mkdir(parents=True, exist_ok=True)
            (self.work / 'zig' / path).write_text(textwrap.dedent(text))
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Zig

            spec = |name, main, output| { name, main, output, group: "app", root: "zig", sources: [], inputs: [], extra: [], link: [], system: [], optimize: Safe }

            half = Zig.library(spec("//half", "half.zig", "libhalf.a"))

            plan : Plan
            plan = {
                outputs: [half.and_then(|built| Zig.executable({
                    ..spec("//app", "main.zig", "app"),
                    sources: ["words", "twice.c"],
                    extra: ["twice.c"],
                    link: [{ built, output: "libhalf.a" }],
                }))],
            }
            """))

        def build():
            log = self.cli('build', 'app')
            binary = self.work / log.split('artifact //app/app: ')[1].splitlines()[0]
            return sorted(re.findall('building (//.*?) ', log)), subprocess.run([binary], capture_output=True, text=True, check=True).stderr

        self.assertEqual(build(), (['//app', '//half', '//half:object'], 'hello 42 7\n'))
        self.assertEqual(build(), ([], 'hello 42 7\n'))
        # Everything that links together follows the target.
        log = self.cli('build', 'app', '--target', 'arm64-linux')
        self.assertEqual(self.machine(log.split('artifact //app/app: ')[1].splitlines()[0]), 183)
        (self.work / 'zig/words/words.zig').write_text('pub const hello = "bye";')
        self.assertEqual(build(), (['//app'], 'bye 42 7\n'))
        # A comment leaves the object's bytes alone, so nothing after it runs.
        library = self.work / 'zig/half.zig'
        library.write_text(library.read_text() + '\n// A comment.\n')
        self.assertEqual(build(), (['//half:object'], 'bye 42 7\n'))

    def test_zig_libc(self):
        # Zig trusts what it compiled only while its own sources keep their inodes,
        # which another copy of the toolchain does not.
        self.reuse_libc()
        (self.shared / '.out/toolchains').unlink()
        digest = hashlib.sha256((ROOT / 'bootstrap.lock').read_bytes()).hexdigest()
        (self.shared / '.out/toolchains').mkdir()
        subprocess.run(['cp', '-r', '--reflink=auto', TOOLCHAINS / digest, self.shared / '.out/toolchains'], check=True)
        (self.work / 'main.c').write_text('#include <stdio.h>\nint main(void) { puts("linked"); }\n')
        (self.work / 'zig').mkdir()
        (self.work / 'zig/main.zig').write_text('extern fn puts(text: [*:0]const u8) c_int;\npub fn main() void {\n    _ = puts("linked");\n}\n')
        targets = ['x86_64-linux-musl', 'aarch64-linux-musl', 'x86_64-windows-gnu']
        tasks = [f'link("//{target}{flag}", "{target}", "{flag}")' for target in targets for flag in ('-O0', '-O2')]
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Zig

            link = |name, target, flag| Zig.with_libc(
                Run({
                    toolchain: "bootstrap.lock",
                    argv: ["/zig", "cc", "-target", target, flag, "main.c", "-o", "/tmp/out/main"],
                    env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }, { name: "ZIG_VERBOSE_CC", value: "1" }],
                    inputs: [Build.source("main.c", "main.c")],
                    outputs: [Build.output("main", "main")],
                }),
                ["-target", target],
            ).and_then(|action| Build.task(name, "runtime", action))

            program = Zig.executable({ name: "//program", group: "runtime", root: "zig", main: "main.zig", sources: [], inputs: [], extra: [], link: [], system: ["c"], optimize: Debug, output: "program" })

            plan : Plan
            plan = { outputs: [program, TASKS] }
            """).replace('TASKS', ', '.join(tasks)))
        log = self.cli('build')
        self.assertEqual(re.findall(r'^building (//zig\S*)', log, re.M), [])
        # Only the programs' own sources are left to compile.
        self.assertEqual(re.findall(r'/zig clang (\S+)', log), ['main.c'] * len(tasks))
        for name in ('//x86_64-linux-musl-O0/main', '//x86_64-linux-musl-O2/main', '//program/program'):
            program = self.work / log.split(f'artifact {name}: ')[1].splitlines()[0]
            self.assertEqual(subprocess.check_output([program], text=True), 'linked\n')

    def test_oils(self):
        # Six compiles Oils, so one script runs alike where the toolchain has no
        # shell and where it has busybox. The name of the program picks the shell.
        self.reuse_oils()
        (self.work / 'words.txt').write_text('one two three\n')
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Oils
            import pf.Plan

            words = [Build.source("words.txt", "data/words.txt")]

            busybox = [{ name: "PATH", value: "/usr/bin:/bin" }]

            plan : Plan
            plan = {
                outputs: [
                    Oils.task("//osh", "runtime", Run({
                        toolchain: "bootstrap.lock",
                        argv: [Oils.osh, "-euc", "set -o pipefail; words=(\\$(< data/words.txt)); echo \\"\\${#words[@]} \\${words[@]:1} \\$1 \\$HOME\\" > /tmp/out/text", "osh", "argument"],
                        env: [],
                        inputs: words,
                        outputs: [Build.output("text", "text")],
                    })),
                    Oils.task("//ysh", "runtime", Capture({
                        toolchain: "node.lock",
                        argv: [Oils.ysh, "-c", "var words = split(\\$(tr a-z A-Z < data/words.txt)); json write ({count: len(words), last: words[-1], home: ENV.HOME})"],
                        env: busybox.append({ name: "HOME", value: "/home" }),
                        inputs: words,
                        output: "json",
                    })),
                    Oils.task("//inside", "runtime", RunIn({
                        directory: "data",
                        stdout: "log",
                        toolchain: "node.lock",
                        argv: [Oils.osh, "-c", "pwd; wc -w < words.txt"],
                        env: busybox,
                        inputs: words,
                        outputs: [],
                    })),
                    Oils.task("//strict", "strict", Capture({
                        toolchain: "bootstrap.lock",
                        argv: [Oils.ysh, "-c", "false; echo reached"],
                        env: [],
                        inputs: [],
                        output: "text",
                    })),
                ],
            }
            """))
        log = self.cli('build')
        made = lambda name: Path(log.split(f'artifact {name}: ')[1].splitlines()[0]).read_text()
        # Without a HOME of its own, an action gets one, which Oils needs to start.
        self.assertEqual(made('//osh/text'), '3 two three argument /tmp\n')
        self.assertEqual(json.loads(made('//ysh/json')), {'count': 3, 'last': 'THREE', 'home': '/home'})
        self.assertEqual(made('//inside/log'), '/tmp/work/data\n3\n')
        self.assertNotIn('building //', self.cli('build'))
        # Unlike OSH, YSH stops at a command that fails.
        self.assertIn('Command failed with status 1', self.cli('build', 'strict', code=1))

    def test_cargo_zig_interop(self):
        self.reuse_oils()
        self.reuse_libc()
        shutil.copytree(ROOT / 'examples/interop', self.work / 'examples/interop', ignore=shutil.ignore_patterns('target'))
        built = lambda log: sorted(re.findall('building (//.*?) ', log))

        def run(log, name):
            binary = self.work / re.findall(rf'^artifact //.*/{name}: (.*)$', log, re.M)[-1]
            result = subprocess.run([binary], capture_output=True, text=True, check=True)
            return result.stdout + result.stderr

        log = self.cli('build', 'interop')
        # CRC-32 of the text, and its length in characters, not bytes.
        self.assertEqual(run(log, 'report'), 'built by Zig, called from Rust: 9e15fb34\n')
        self.assertEqual(run(log, 'count'), 'built by Rust, called from Zig: \u00e9 has 33 characters\n')
        self.assertEqual(built(self.cli('build', 'interop')), [])

        # Each edit reaches the program in the other language, and no further.
        source = self.work / 'examples/interop/checksum.zig'
        source.write_text(source.read_text().replace('Crc32', 'Adler32'))
        log = self.cli('build', 'interop')
        self.assertEqual(built(log), ['//cargo:report@0.1.0/report', '//interop:checksum', '//interop:checksum:object'])
        self.assertEqual(run(log, 'report'), 'built by Zig, called from Rust: a4ce0ab9\n')
        source = self.work / 'examples/interop/text/src/lib.rs'
        source.write_text(source.read_text().replace('chars().count()', 'chars().count() + 1000'))
        log = self.cli('build', 'interop')
        self.assertIn('//interop:count/link', built(log))
        self.assertNotIn('//cargo:report@0.1.0/report', built(log))
        self.assertIn('has 1033 characters', run(log, 'count'))

        manifest = self.work / 'examples/interop/text/Cargo.toml'
        manifest.write_text(manifest.read_text().replace('staticlib', 'rlib'))
        self.assertIn('needs the crate type staticlib', self.cli('build', 'interop', code=1))

    def test_kept_trees(self):
        # bwrap takes at most 9,000 arguments, so neither thousands of links nor
        # thousands of overlaid files can each be a mount.
        (self.work / 'src').mkdir()
        (self.work / 'src/own').write_text('own')
        (self.work / 'src/f1').write_text('stale')
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |name, group, script, inputs, outputs| Build.task(name, group, Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs,
                outputs,
            }))

            made = sh("//made", "x", "mkdir tree/pkg /tmp/out/files; echo kept > tree/pkg/file; ln -s ../src tree/out; seq 5000 | while read i; do ln -s pkg/file tree/l\\$i; echo f\\$i > /tmp/out/files/f\\$i; done", [], [Build.tree("tree", "tree"), Build.output("files", "files")])

            use = |name, script, extra| made.and_then(|built| sh("//${name}", name, script, [
                Build.source("src", "src"),
                Build.artifact(built, "tree", "tree"),
                Build.overlay(built, "files", "src"),
            ].concat(extra(built)), [Build.output("text", "text")]))

            plan : Plan
            plan = {
                outputs: [
                    use("read", "{ ls tree src | wc -l; cat tree/l5000 src/own src/f1; touch tree/new; } > /tmp/out/text", |_| []),
                    use("write", "echo changed > tree/pkg/file", |_| []),
                    use("escape", "true", |built| [Build.overlay(built, "files", "tree/out")]),
                ],
            }
            """))
        log = self.cli('build', 'read')
        text = (self.work / log.split('artifact //read/text: ')[1].splitlines()[0]).read_text()
        self.assertEqual(text, '10006\nkept\nownf1\n')
        self.assertIn('Read-only file system', self.cli('build', 'write', code=1))
        # An overlay must not write through a link on the host.
        self.assertIn('NonRegularFile', self.cli('build', 'escape', code=1))
        self.assertEqual((self.work / 'src/f1').read_text(), 'stale')

    def test_outlines(self):
        # An outline has every file, and the bytes of those that it keeps.
        src = self.work / 'src'
        files = {'Cargo.toml': 'manifest', 'main.rs': 'code', 'sub/Cargo.toml': 'inner', 'sub/lib.rs': 'more', 'sub/.cargo/config.toml': 'config'}
        for path, text in files.items():
            (src / path).parent.mkdir(parents=True, exist_ok=True)
            (src / path).write_text(text)
        (src / 'link').symlink_to('main.rs')
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            plan : Plan
            plan = { outputs: [Build.task("//list", "list", Capture({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", "cd src; for file in \\$(find . -type f | sort); do echo \\"\\$file=\\$(cat \\$file)\\"; done; readlink link"],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs: [Build.outline("src", "src", ["Cargo.toml", ".cargo"])],
                output: "text",
            }))] }
            """))

        def listed():
            log = self.cli('build', 'list')
            return 'building //list' in log, (self.work / 'result/text').read_text().split()

        kept = ['./Cargo.toml=manifest', './main.rs=', './sub/.cargo/config.toml=config', './sub/Cargo.toml=inner', './sub/lib.rs=', 'main.rs']
        self.assertEqual(listed(), (True, kept))
        for path in ('main.rs', 'sub/lib.rs'):
            (src / path).write_text('edited')
        self.assertEqual(listed(), (False, kept))
        (src / 'sub/Cargo.toml').write_text('other')
        kept[3] = './sub/Cargo.toml=other'
        self.assertEqual(listed(), (True, kept))
        (src / 'sub/new.rs').write_text('new')
        kept.insert(5, './sub/new.rs=')
        self.assertEqual(listed(), (True, kept))

    def test_source_links(self):
        # A source's links reach the sandbox as links. Nothing on the host follows one.
        host = self.work / 'host'
        host.mkdir()
        (host / 'secret').write_text('secret')
        src = self.work / 'src'
        (src / 'real').mkdir(parents=True)
        (src / 'real/file').write_text('file')
        links = {'in': 'real/file', 'dir': 'real', 'up': '../host', 'abs': str(host / 'secret'), 'gone': 'missing'}
        for name, target in links.items():
            (src / name).symlink_to(target)
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            sh = |name, script, inputs, outputs| Build.task("//${name}", name, Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs: [Build.source("src", "src")].concat(inputs),
                outputs,
            }))

            text = [Build.output("text", "text")]

            plan : Plan
            plan = {
                outputs: [
                    sh("read", "cd src; { for l in in dir up abs gone; do readlink \\$l; done; cat in dir/file; cat up/secret abs gone 2>/dev/null || echo; } > /tmp/out/text", [], text),
                    sh("input", "touch /tmp/out/text", [Build.text("x", "src/up/written")], text),
                    sh("beside", "touch /tmp/out/text", [Build.source("plan.roc", "src/up/written")], text),
                    sh("output", "true", [], [Build.tree("tree", "src/up/tree")]),
                    sh("publish", "cp -r src /tmp/out/text", [], text),
                ],
            }
            """))

        def read():
            log = self.cli('build', 'read')
            return re.findall(r'^building (\S+)', log, re.M), (self.work / log.split('artifact //read/text: ')[1].splitlines()[0]).read_text()

        self.assertEqual(read(), (['//read'], '\n'.join(links.values()) + '\nfilefile\n'))
        # What a link names on the host is no input, but the link itself is.
        (host / 'secret').write_text('edited')
        self.assertEqual(read()[0], [])
        (src / 'gone').unlink()
        (src / 'gone').symlink_to('other')
        ran, text = read()
        self.assertEqual((ran, 'other' in text), (['//read'], True))
        for group in ('input', 'beside', 'output'):
            self.assertIn('OverlappingInputPath', self.cli('build', group, code=1))
        self.assertIn('NonRegularFile', self.cli('build', 'publish', code=1))
        self.assertEqual([path.name for path in host.iterdir()], ['secret'])

    def test_pnpm_workspace(self):
        self.reuse_oils()
        # A repository with only a plan, where Six supplies its platform and locks.
        repo = self.work / 'elsewhere'
        shutil.copytree(ROOT / 'examples/pnpm', repo)
        example = self.plan.read_text().split('pnpm_report = ')[1].split('\n\n')[0]
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pnpm

            report = EXAMPLE

            plan : Plan
            plan = { outputs: [Build.target({ name: "//app", group: "runtime", outputs: ["log", "files"] }, report)] }
            """).replace('EXAMPLE', example.replace('examples/pnpm', '').replace('outputs: [] }', 'outputs: ["node_modules/.cache"] }')))

        def build(code=0):
            log = self.cli('build', cwd=repo, code=code)
            return log, re.findall(r'^building //pnpm(\S+)', log, re.M)

        def output(log, name):
            return (repo / log.split(f'artifact //pnpm:start/{name}: ')[1].splitlines()[0])

        def script(command):
            path = repo / 'package.json'
            path.write_text(re.sub(r'"start": ".*"', lambda _: f'"start": {json.dumps(command)}', path.read_text()))

        log, ran = build()
        self.assertEqual(ran, [':node', ':install', '/greeting:build', '/app:build', ':start'])
        self.assertEqual(output(log, 'log').read_text(), 'Hello, pnpm! 3 is odd.\n')
        self.assertEqual(build()[1], [])
        # The plans for public repositories still fit the platform.
        for plan in (ROOT / 'examples/repositories').glob('*/plan.roc'):
            shutil.copy(plan, repo / 'other.roc')
            checked = subprocess.run([ROOT / '.out/roc', 'check', 'other.roc'], cwd=repo, capture_output=True, text=True)
            self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
        # Local installs and builds never reach an action.
        for stale in ('greeting/dist/index.js', 'greeting/node_modules/x.js', 'app/dist/main.js', 'node_modules/is-odd/index.js'):
            (repo / stale).parent.mkdir(parents=True, exist_ok=True)
            (repo / stale).write_text('stale')
        self.assertEqual(build()[1], [])
        # A member rebuilds what uses it, and not what it uses.
        source = repo / 'app/src/build.js'
        source.write_text(source.read_text().replace('count = 3', 'count = 4'))
        log, ran = build()
        self.assertEqual((ran, output(log, 'log').read_text()), (['/app:build', ':start'], 'Hello, pnpm! 4 is even.\n'))
        source = repo / 'greeting/src/index.js'
        source.write_text(source.read_text().replace('Hello', 'Bye'))
        log, ran = build()
        self.assertEqual((ran, output(log, 'log').read_text()), (['/greeting:build', '/app:build', ':start'], 'Bye, pnpm! 4 is even.\n'))
        # Scripts can add caches to node_modules, but not change its packages.
        script('mkdir node_modules/.cache && echo kept > node_modules/.cache/note')
        self.assertEqual((output(build()[0], 'files') / 'node_modules/.cache/note').read_text(), 'kept\n')
        script('echo changed > app/node_modules/is-odd/index.js')
        self.assertIn('Read-only file system', build(1)[0])
        shared = (repo / 'plan.roc').read_text()
        (repo / 'plan.roc').write_text(shared.replace('modules: Shared', 'modules: Copied'))
        script('echo changed > app/node_modules/is-odd/index.js && cat app/node_modules/is-odd/index.js')
        self.assertEqual(output(build()[0], 'log').read_text(), 'changed\n')
        (repo / 'plan.roc').write_text(shared)
        script('head -c 3 app/node_modules/is-odd/index.js')
        self.assertEqual(output(build()[0], 'log').read_text(), '/*!')
        lock = repo / 'pnpm-lock.yaml'
        text = lock.read_text()
        for old, new, reason in [('sha512-CQpnW', 'sha512-DQpnW', 'SourceChecksumMismatch'),
                                 ('link:../greeting', 'link:../../greeting', 'app uses ../../greeting, which is outside the workspace'),
                                 ("lockfileVersion: '9.0'", "lockfileVersion: '6.0'", 'does not have version 9.0'),
                                 ('{integrity: sha512-CQpnW', '{tarball: https://example.com/x.tgz, integrity: sha512-CQpnW',
                                  'fetches from an undeclared origin')]:
            self.assertIn(old, text)
            lock.write_text(text.replace(old, new))
            self.assertIn(reason, build(1)[0])

    def test_pnpm_registries(self):
        self.reuse_oils()
        # Packages from JSR, GitHub and another default registry, in one install.
        repo = self.work / 'registries'
        repo.mkdir()
        ten = json.loads((ROOT / 'examples/pnpm/package.json').read_text())['packageManager']
        (repo / 'package.json').write_text(json.dumps({
            'packageManager': ten.split('+')[0], 'scripts': {'start': 'node -p "[require(\'ms\')(60000), require(\'is-even\')(4), fs.existsSync(\'node_modules/@luca/flag/package.json\')].join()"'},
            'dependencies': {'@luca/flag': 'jsr:1.0.1', 'is-even': '1.0.0', 'ms': 'git+https://github.com/vercel/ms.git#2.1.3'}}))
        (repo / '.npmrc').write_text('@jsr:registry=https://npm.jsr.io/\n')
        (repo / 'pnpm-workspace.yaml').write_text('packages: []\nregistries:\n  default: https://registry.yarnpkg.com/\n')
        archive = 'https://codeload.github.com/vercel/ms/tar.gz/1c6264b795492e8fdecbc82cb8802fcfbfc08d26'
        locked = textwrap.dedent("""\
            lockfileVersion: '9.0'

            settings:
              autoInstallPeers: true
              excludeLinksFromLockfile: false

            importers:

              .:
                dependencies:
                  '@luca/flag':
                    specifier: jsr:1.0.1
                    version: '@jsr/luca__flag@1.0.1'
                  is-even:
                    specifier: 1.0.0
                    version: 1.0.0
                  ms:
                    specifier: git+https://github.com/vercel/ms.git#2.1.3
                    version: https://codeload.github.com/vercel/ms/tar.gz/1c6264b795492e8fdecbc82cb8802fcfbfc08d26

            packages:

              '@jsr/luca__flag@1.0.1':
                resolution: {integrity: sha512-739AhIoEZZJQxfn1YpP8xq/M4S3J4em3JH2HRipaCGKwdySJIpKVuHixCIKmZGMeOuQi9u7GCN/gWhrQTXxLaQ==, tarball: https://npm.jsr.io/~/11/@jsr/luca__flag/1.0.1.tgz}

              is-buffer@1.1.6:
                resolution: {integrity: sha512-NcdALwpXkTm5Zvvbk7owOUSvVvBKDgKP5/ewfXEznmQFfs4ZRmanOeKBTjRVjka3QFoN6XJ+9F3USqfHqTaU5w==}

              is-even@1.0.0:
                resolution: {integrity: sha512-LEhnkAdJqic4Dbqn58A0y52IXoHWlsueqQkKfMfdEnIYG8A1sm/GHidKkS6yvXlMoRrkM34csHnXQtOqcb+Jzg==}
                engines: {node: '>=0.10.0'}

              is-number@3.0.0:
                resolution: {integrity: sha512-4cboCqIpliH+mAvFNegjZQ4kgKc3ZUhQVr3HvWbSh5q3WH2v82ct+T2Y1hdU5Gdtorx/cLifQjqCbL7bpznLTg==}
                engines: {node: '>=0.10.0'}

              is-odd@0.1.2:
                resolution: {integrity: sha512-Ri7C2K7o5IrUU9UEI8losXJCCD/UtsaIrkR5sxIcFg4xQ9cRJXlWA5DQvTE0yDc0krvSNLsRGXN11UPS6KyfBw==}
                engines: {node: '>=0.10.0'}

              kind-of@3.2.2:
                resolution: {integrity: sha512-NOW9QQXMoZGg/oqnVNoNTTIFEIid1627WCffUBJEdMxYApq7mNE7CpzucIPc+ZQg25Phej7IJSmX3hO+oblOtQ==}
                engines: {node: '>=0.10.0'}

              ms@https://codeload.github.com/vercel/ms/tar.gz/1c6264b795492e8fdecbc82cb8802fcfbfc08d26:
                resolution: {tarball: https://codeload.github.com/vercel/ms/tar.gz/1c6264b795492e8fdecbc82cb8802fcfbfc08d26}
                version: 2.1.3

            snapshots:

              '@jsr/luca__flag@1.0.1': {}

              is-buffer@1.1.6: {}

              is-even@1.0.0:
                dependencies:
                  is-odd: 0.1.2

              is-number@3.0.0:
                dependencies:
                  kind-of: 3.2.2

              is-odd@0.1.2:
                dependencies:
                  is-number: 3.0.0

              kind-of@3.2.2:
                dependencies:
                  is-buffer: 1.1.6

              ms@https://codeload.github.com/vercel/ms/tar.gz/1c6264b795492e8fdecbc82cb8802fcfbfc08d26: {}
            """)
        (repo / 'pnpm-lock.yaml').write_text(locked)
        plan = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Node
            import pf.Plan
            import pf.Pnpm

            app_ = Pnpm.install({ name: "//app", group: "app", root: "", node: Node.release("24.24.0", Musl), config: [".npmrc", "pnpm-workspace.yaml"], sources: [], scripts: [], outputs: [], env: [] }).with_origins(["https://npm.jsr.io", "https://codeload.github.com", "https://registry.yarnpkg.com"])

            plan : Plan
            plan = { outputs: [Build.target({ name: "//ran", group: "runtime", outputs: ["log"] }, app_.and_then(|workspace| Pnpm.run(workspace, { name: "//app:ran", group: "app", member: ".", args: ["--silent", "start"], modules: Shared, sources: [], inputs: [], outputs: [] })))] }
            """)
        (repo / 'plan.roc').write_text(plan)
        log = self.cli('lock', cwd=repo)
        self.assertEqual((repo / log.split('artifact //app:ran/log: ')[1].splitlines()[0]).read_text(), '1m,true,true\n')
        # Only what neither package.json nor the lockfile hashes is in Six's lock.
        self.assertEqual([line.split(' ')[1] for line in (repo / 'six.lock').read_text().splitlines()],
                         [archive, f"https://registry.yarnpkg.com/pnpm/-/pnpm-{ten.split('@')[1].split('+')[0]}.tgz"])
        self.assertNotIn('building //app', self.cli('build', cwd=repo))
        (repo / 'plan.roc').write_text(plan.replace('"https://npm.jsr.io", ', ''))
        self.assertIn('fetches from an undeclared origin', self.cli('build', cwd=repo, code=1))
        (repo / 'plan.roc').write_text(plan)
        lock = (repo / 'six.lock').read_text()
        (repo / 'six.lock').unlink()
        self.assertIn('six.lock has no hash for it; run `six lock`', self.cli('build', cwd=repo, code=1))
        (repo / 'six.lock').write_text(lock)

        # pnpm clones what other hosts keep in git, so it gets their archives of
        # the commit instead. Two packages here share one.
        commit = '1c6264b795492e8fdecbc82cb8802fcfbfc08d26'
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, text in {f'{part}/{file}': text for part in ('one', 'two') for file, text in {
                    'package.json': json.dumps({'name': part, 'version': '1.0.0'}), 'index.js': f'module.exports = "{part}"'}.items()}.items():
                info = tarfile.TarInfo(f'repo-{commit}/{name}')
                info.size = len(text)
                tar.addfile(info, io.BytesIO(text.encode()))
        _, env, origin, requests = self.https({f'/me/repo/archive/{commit}.tar.gz': data.getvalue()})
        (repo / 'package.json').write_text(json.dumps({
            'packageManager': ten.split('+')[0], 'scripts': {'start': 'node -p "require(\'one\') + require(\'two\')"'},
            'dependencies': {part: f'git+{origin}/me/repo.git#{commit}&path:/{part}' for part in ('one', 'two')}}))
        locked = f"lockfileVersion: '9.0'\n\nsettings:\n  autoInstallPeers: true\n  excludeLinksFromLockfile: false\n\nimporters:\n\n  .:\n    dependencies:\n" + ''.join(
            f'      {part}:\n        specifier: git+{origin}/me/repo.git#{commit}&path:/{part}\n        version: git+{origin}/me/repo.git#{commit}&path:/{part}\n' for part in ('one', 'two')) + '\npackages:\n' + ''.join(
            f'\n  {part}@git+{origin}/me/repo.git#{commit}&path:/{part}:\n    resolution: {{commit: {commit}, path: /{part}, repo: {origin}/me/repo.git, type: git}}\n    version: 1.0.0\n' for part in ('one', 'two')) + '\nsnapshots:\n' + ''.join(
            f'\n  {part}@git+{origin}/me/repo.git#{commit}&path:/{part}: {{}}\n' for part in ('one', 'two'))
        (repo / 'pnpm-lock.yaml').write_text(locked)
        (repo / 'plan.roc').write_text(plan.replace('https://npm.jsr.io', origin))
        log = self.cli('lock', cwd=repo, env=env)
        self.assertEqual((repo / log.split('artifact //app:ran/log: ')[1].splitlines()[0]).read_text(), 'onetwo\n')
        self.assertEqual(len(requests), 1)
        (repo / 'pnpm-lock.yaml').write_text(locked.replace(f'repo: {origin}', 'repo: file:///srv'))
        self.assertIn('is in a git repository without an https address: file:///srv/me/repo.git', self.cli('build', cwd=repo, code=1, env=env))

    def test_pnpm_platforms(self):
        self.reuse_oils()
        # One plan and lockfile pick each CPU's and C library's own Node and native packages.
        repo = self.work / 'elsewhere'
        shutil.copytree(ROOT / 'examples/pnpm', repo)
        native = {
            'arm64-glibc': 'sha512-yHRqS2owEXe6Hic9z6Mh1ECsCd+ODVOGvZDyciqRd21+v+o+DnXMOrw50DSpIG2sb8GPEaPPmfeCAWKPJdq46g==',
            'arm64-musl': 'sha512-WhB2e/V7rqdHHWZusBSPuy5Ei8S6lSz6FE5TKKQz5h3a0O+C+mhY7vxU9b/stqvMb8beLnPY82ZrFTLKs+SrKA==',
            'x64-glibc': 'sha512-ulGE6x6Oz6iAwg75T8YQSoguBWasniIbX+QWpaYPcCnDOpdWX3k+4xbEYPZVLxOuoJI+svJJPD3sEj8G7lrQ3A==',
            'x64-musl': 'sha512-tkBYKt7YQrjIJWYDnto2YgO8MRkjlMTSNoRHzsXinBqbLdeOM3L32wPZJvIZxqaLMfSlS/4sUjH/6STVP/XDLw==',
        }
        name = '@parcel/watcher-linux-'
        manifest = json.loads((repo / 'package.json').read_text())
        manifest['optionalDependencies'] = {name + key: '2.6.0' for key in native}
        manifest['scripts']['start'] += ' && node -p "process.arch" && ls node_modules/@parcel && node -e "require(\'@parcel/\' + fs.readdirSync(\'node_modules/@parcel\')[0])"'
        (repo / 'package.json').write_text(json.dumps(manifest))
        lock = (repo / 'pnpm-lock.yaml').read_text().replace('  .: {}\n', '  .:\n    optionalDependencies:\n' + ''.join(
            f"      '{name}{key}':\n        specifier: 2.6.0\n        version: 2.6.0\n" for key in native))
        lock = lock.replace('packages:\n', 'packages:\n' + ''.join(
            f"\n  '{name}{key}@2.6.0':\n    resolution: {{integrity: {sri}}}\n    engines: {{node: '>= 10.0.0'}}\n"
            f"    cpu: [{key.split('-')[0]}]\n    os: [linux]\n    libc: [{key.split('-')[1]}]\n" for key, sri in native.items()))
        lock = lock.replace('snapshots:\n', 'snapshots:\n' + ''.join(f"\n  '{name}{key}@2.6.0':\n    optional: true\n" for key in native))
        (repo / 'pnpm-lock.yaml').write_text(lock)
        newer = {'11.29.1': '+sha512.c13adfdbf6ba9addb9714ca4dc9538819d49c16ed3f142ff1d509c259df825378f6884aa6c673b0c67ded5d08e7ca5e052393a4d638f72ef3981472989836c73', '12.30.1': ''}
        example = self.plan.read_text().split('pnpm_report = ')[1].split('\n\n')[0].replace('examples/pnpm', '')
        plan = ('app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }\n\nimport pf.Build\nimport pf.Node\nimport pf.Plan\nimport pf.Pnpm\n\nreport = ' + example +
                '\n\nplan : Plan\nplan = { outputs: [Build.target({ name: "//app", group: "runtime", outputs: ["log"] }, report)] }\n')

        def build(six, code=0):
            result = subprocess.run([six, 'build', '-v'], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
            self.assertEqual(result.returncode, code, result.stdout)
            return result.stdout

        for cpu, six in [('x64', SIX)] + ([('arm64', self.arm64())] if EMULATED else []):
            # Six's own locks pin releases that `Node` also knows, with the same text.
            musl = '22.12.0' if cpu == 'x64' else '22.21.1'
            (repo / '.nvmrc').write_text('v22.12.0\n')
            for node, libc, lock in [('Build.ready("node.lock")', 'musl', None), (f'Node.release("{musl}", Musl)', 'musl', 'node'),
                                     ('Node.file(".nvmrc", Glibc)', 'glibc', 'node-glibc')]:
                (repo / 'plan.roc').write_text(plan.replace('Build.ready("node.lock")', node))
                log = build(six)
                path = log.split('artifact //pnpm:start/log: ')[1].splitlines()[0]
                self.assertEqual((repo / path).read_text(), f'Hello, pnpm! 3 is odd.\n{cpu}\nwatcher-linux-{cpu}-{libc}\n')
                self.assertNotIn('building //', build(six))
                if lock:
                    own = (ROOT / f'{lock}{"-aarch64" * (cpu == "arm64")}.lock').read_text()
                    self.assertIn(own, [path.read_text() for path in (repo / '.out/locks').iterdir() if len(path.stem) == 64])
            # The workspace can ask for packages of other platforms too.
            settings = repo / 'pnpm-workspace.yaml'
            before = settings.read_text()
            settings.write_text(before + 'supportedArchitectures:\n  libc:\n    - current\n    - musl\n')
            path = build(six).split('artifact //pnpm:start/log: ')[1].splitlines()[0]
            self.assertIn(f'\nwatcher-linux-{cpu}-glibc\nwatcher-linux-{cpu}-musl\n', (repo / path).read_text())
            settings.write_text(before)
            if cpu == 'arm64':
                (repo / 'plan.roc').write_text(plan.replace('Build.ready("node.lock")', 'Node.file(".nvmrc", Musl)'))
                self.assertIn('Node 22.12.0 has no musl build for arm64; use Glibc', build(six, 1))
                (repo / 'plan.roc').write_text(plan)
                shutil.copy(ROOT / 'node.lock', repo)
                self.assertIn('node.lock pins x86-64 tools; add node-aarch64.lock', build(six, 1))
            # pnpm 11 and 12, in a project that keeps packages in pnpm's store.
            settings, locked = (repo / 'pnpm-workspace.yaml').read_text(), (repo / 'pnpm-lock.yaml').read_text()
            (repo / 'pnpm-workspace.yaml').write_text(settings + 'enableGlobalVirtualStore: true\n')
            for version, libc in [('11.29.1', 'Musl'), ('12.30.1', 'Musl'), ('12.30.1', 'Glibc')]:
                (repo / 'package.json').write_text(json.dumps(manifest | {'packageManager': f'pnpm@{version}{newer[version]}'}))
                (repo / 'plan.roc').write_text(plan.replace('Build.ready("node.lock")', f'Node.release("24", {libc})'))
                if version == '12.30.1' and libc == 'Musl':
                    # `pmOnFail: ignore` leaves pnpm out of the lockfile, so Six's lock has it.
                    workspace = (repo / 'pnpm-workspace.yaml').read_text()
                    (repo / 'pnpm-workspace.yaml').write_text(workspace + 'pmOnFail: ignore\n')
                    self.assertIn('run `six lock`', build(six, 1))
                    subprocess.run([six, 'lock'], cwd=repo, check=True, capture_output=True, timeout=900)
                    self.assertIn(f'/@pnpm/exe.linux-{cpu}-musl/-/', (repo / 'six.lock').read_text())
                    (repo / 'six.lock').unlink()
                    (repo / 'pnpm-workspace.yaml').write_text(workspace)
                    (repo / 'pnpm-lock.yaml').write_text(PNPM_12_PIN + locked)
                path = build(six).split('artifact //pnpm:start/log: ')[1].splitlines()[0]
                self.assertEqual((repo / path).read_text(), f'Hello, pnpm! 3 is odd.\n{cpu}\nwatcher-linux-{cpu}-{libc.lower()}\n')
                self.assertNotIn('building //', build(six))
            (repo / 'pnpm-workspace.yaml').write_text(settings)
            (repo / 'package.json').write_text(json.dumps(manifest))
            (repo / 'pnpm-lock.yaml').write_text(locked)
            (repo / '.nvmrc').write_text('lts/*\n')
            (repo / 'plan.roc').write_text(plan.replace('Build.ready("node.lock")', 'Node.file(".nvmrc", Musl)'))
            self.assertIn('Six knows no Node release lts/*', build(six, 1))

    def test_pnpm_runtime(self):
        self.reuse_oils()
        # A project that pins Node as a dependency runs the toolchain's copy of it.
        repo = self.work / 'runtime'
        repo.mkdir()
        plan = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Node
            import pf.Plan
            import pf.Pnpm

            app_ = Pnpm.install({ name: "//app", group: "app", root: "", node: NODE, config: [], sources: [], scripts: [], outputs: [], env: [] })

            plan : Plan
            plan = { outputs: [Build.target({ name: "//version", group: "runtime", outputs: ["log"] }, app_.and_then(|workspace| Pnpm.run(workspace, { name: "//app:version", group: "app", member: ".", args: ["--silent", "start"], modules: Shared, sources: [], inputs: [], outputs: [] })))] }
            """)
        ten = json.loads((ROOT / 'examples/pnpm/package.json').read_text())['packageManager']
        # pnpm 10 and later versions describe the executable differently.
        for pnpm, before, executable in [(ten, '', ' bin/node'), ('pnpm@12.30.1', PNPM_12_PIN, '\n              node: bin/node')]:
            (repo / 'package.json').write_text(json.dumps({
                'packageManager': pnpm, 'scripts': {'start': 'node -p process.version && node_modules/.bin/node -p process.execPath'},
                'devEngines': {'runtime': {'name': 'node', 'version': '24.9.0', 'onFail': 'download'}}}))
            (repo / 'pnpm-lock.yaml').write_text(before + textwrap.dedent("""\
                lockfileVersion: '9.0'

                settings:
                  autoInstallPeers: true
                  excludeLinksFromLockfile: false

                importers:

                  .:
                    devDependencies:
                      node:
                        specifier: runtime:24.9.0
                        version: runtime:24.9.0

                packages:

                  node@runtime:24.9.0:
                    resolution:
                      type: variations
                      variants:
                        - resolution:
                            archive: tarball
                            bin:EXECUTABLE
                            integrity: sha256-zvLmWJf5cIi1EvkiiWpW3j7AYU0CCBbvDst2KQ5wi4E=
                            type: binary
                            url: https://nodejs.org/download/release/v24.9.0/node-v24.9.0-linux-x64.tar.gz
                          targets:
                            - cpu: x64
                              os: linux
                    version: 24.9.0
                    hasBin: true

                snapshots:

                  node@runtime:24.9.0: {}
                """).replace('EXECUTABLE', executable))
            (repo / 'plan.roc').write_text(plan.replace('NODE', 'Node.file("pnpm-lock.yaml", Musl)'))
            log = self.cli('build', cwd=repo)
            self.assertEqual((repo / log.split('artifact //app:version/log: ')[1].splitlines()[0]).read_text(), 'v24.9.0\n/usr/local/bin/node\n')
            self.assertNotIn('building //', self.cli('build', cwd=repo))
        (repo / 'plan.roc').write_text(plan.replace('NODE', 'Node.release("24.10.0", Musl)'))
        self.assertIn("pnpm-lock.yaml pins Node 24.9.0, but the plan's Node is 24.10.0", self.cli('build', cwd=repo, code=1))

    def test_pnpm_script_objects(self):
        self.reuse_oils()
        # Scripts say what they need, and the workspace says where they run.
        repo = self.work / 'objects'
        shutil.copytree(ROOT / 'examples/pnpm', repo)

        def scripts(path, scripts):
            manifest = json.loads((repo / path).read_text())
            (repo / path).write_text(json.dumps(manifest | {'scripts': scripts}))

        scripts('greeting/package.json', {'typegen': 'echo kind > src/kind.txt', 'build': 'test -f src/kind.txt && mkdir -p dist && cp src/index.js dist'})
        scripts('app/package.json', {'build': 'mkdir -p dist && node src/build.js > dist/main.js'})
        scripts('package.json', {'bundle': 'mkdir out && cat greeting/src/kind.txt notes.txt > out/all.txt && node app/dist/main.js >> out/all.txt', 'check': 'cat out/all.txt && test ! -e notes.txt'})
        (repo / 'notes.txt').write_text('notes\n')
        plan = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pnpm

            typegen = Pnpm.script("typegen", { writes: ["src/kind.txt"] })

            build = Pnpm.script("build", { needs: [typegen], writes: ["dist"] })

            bundle = Pnpm.script("bundle", { needs: [build], reads: ["notes.txt"], writes: ["out"] })

            check = Pnpm.script("check", { needs: [bundle] })

            plan : Plan
            plan = { outputs: Pnpm.workspace({ node: Build.ready("node.lock"), root: [bundle, check], each_package: [typegen, build] }) }
            """)
        (repo / 'plan.roc').write_text(plan)

        def build(name):
            log = self.cli('build', name, cwd=repo)
            return log, set(re.findall(r'^building //workspace/(\S+)', log, re.M))

        log, ran = build('check')
        self.assertTrue((repo / log.split('artifact //workspace/.:run:check/log: ')[1].splitlines()[0]).read_text().endswith('kind\nnotes\nHello, pnpm! 3 is odd.\n'))
        self.assertIn('greeting:run:typegen', ran)
        self.assertEqual(build('check')[1], set())
        (repo / 'notes.txt').write_text('edited\n')
        self.assertEqual(build('check')[1], {'.:run:bundle', '.:run:check'})
        self.assertEqual(build('build')[1], set())
        for old, new, message in [('[typegen, build]', '[build]', 'needs typegen, which the workspace does not list'), ('Pnpm.script("typegen"', 'Pnpm.script("typgen"', 'lists the script typgen, but no package has it')]:
            (repo / 'plan.roc').write_text(plan.replace(old, new))
            self.assertIn(message, self.cli('build', 'check', cwd=repo, code=1))

        # A command has arguments and files from another build, and `only` leaves out packages that nothing chosen uses.
        plan = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pnpm

            made = Build.task("//made", "x", Run({ toolchain: "node.lock", argv: ["/bin/sh", "-c", "echo made > /tmp/out/text"], env: [], inputs: [], outputs: [Build.output("text", "text")] }))

            typegen = Pnpm.script("typegen", { writes: ["src/kind.txt"] })

            build = Pnpm.script("build", { needs: [typegen], writes: ["dist"] })

            show = Pnpm.command("show", ["run", "print", "it's here"], { needs: [build], inputs: made.map(|built| [Build.artifact(built, "text", "made/text")]) })

            plan : Plan
            plan = { outputs: Pnpm.workspace({ node: Build.ready("node.lock"), root: [show], each_package: [typegen, build], only: ["greeting"] }) }
            """)
        scripts('package.json', {'print': "f() { cat made/text; echo \"$1\"; test -f greeting/dist/index.js && test ! -e app/dist; }; f"})
        (repo / 'plan.roc').write_text(plan)
        log, ran = build('show')
        self.assertTrue((repo / log.split('artifact //workspace/.:run:show/log: ')[1].splitlines()[0]).read_text().endswith("made\nit's here\n"))
        self.assertFalse([name for name in ran if name.startswith('app:run')])
        self.assertEqual(build('greeting')[1], set())
        (repo / 'plan.roc').write_text(plan.replace('only: ["greeting"]', 'only: ["greting"]'))
        self.assertIn('lists greting, which is not a package', self.cli('build', 'show', cwd=repo, code=1))

    def test_pnpm_fetched_source(self):
        self.reuse_oils()
        # A workspace in another repository, whose scripts write beside their sources.
        other = self.work / 'other'
        shutil.copytree(ROOT / 'examples/pnpm', other, ignore=shutil.ignore_patterns('node_modules', 'dist'))
        manifest = json.loads((other / 'greeting/package.json').read_text())
        (other / 'greeting/package.json').write_text(json.dumps(manifest | {'scripts': {'build': 'echo made > src/made.txt && mkdir dist && cp src/* dist'}}))
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            tar.add(other, 'other-1')
        _, env, base, _ = self.https({'/other.tgz': data.getvalue()})
        repo = self.work / 'mine'
        repo.mkdir()
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pnpm

            other = Build.fetch({ name: "//other", group: "x", url: "BASE/other.tgz", digest: Sha256("HASH"), unpack: TarGz({ strip: 1 }) })

            build = Pnpm.script("build", { writes: ["dist"] })

            start = Pnpm.command("start", ["--silent", "start"], { needs: [build] })

            plan : Plan
            plan = { outputs: Pnpm.workspace({ source: Fetched(other), node: Build.ready("node.lock"), root: [start], each_package: [build] }) }
            """).replace('BASE', base).replace('HASH', hashlib.sha256(data.getvalue()).hexdigest()))
        # npm's registry needs the usual certificates beside the local server's.
        bundle = self.work / 'all.pem'
        bundle.write_text(Path(ssl.get_default_verify_paths().cafile or '/etc/ssl/certs/ca-certificates.crt').read_text() + (self.out / 'cert.pem').read_text())
        env['CURL_CA_BUNDLE'] = str(bundle)
        log = self.cli('build', cwd=repo, env=env)
        self.assertIn('Hello, pnpm! 3 is odd.', (repo / log.split('artifact //workspace/.:run:start/log: ')[1].splitlines()[0]).read_text())
        files = repo / log.split('artifact //workspace/greeting:run:build/files: ')[1].splitlines()[0]
        self.assertEqual((files / 'dist/made.txt').read_text(), 'made\n')
        self.assertNotIn('building //', self.cli('build', cwd=repo, env=env))

    def test_pnpm_install_scripts(self):
        self.reuse_oils()
        # Only packages that the workspace lists run install scripts, without a
        # network, but with what the plan gives them.
        repo = self.work / 'scripts'
        script = 'node -e "fetch(\'https://registry.npmjs.org\').catch(() => fs.appendFileSync(\'ran.txt\', process.env.npm_package_name + \' ran offline\' + fs.readFileSync(process.env.npm_config_listed_module)))"'
        for name in ('listed', 'other'):
            (repo / name).mkdir(parents=True)
            (repo / name / 'package.json').write_text(json.dumps({'name': name, 'version': '1.0.0', 'scripts': {'postinstall': script}}))
        locked = textwrap.dedent("""\
            lockfileVersion: '9.0'

            settings:
              autoInstallPeers: true
              excludeLinksFromLockfile: false

            importers:

              .:
                dependencies:
                  listed:
                    specifier: file:listed
                    version: file:listed
                  other:
                    specifier: file:other
                    version: file:other

            packages:

              listed@file:listed:
                resolution: {directory: listed, type: directory}

              other@file:other:
                resolution: {directory: other, type: directory}

            snapshots:

              listed@file:listed: {}

              other@file:other: {}
            """)
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Node
            import pf.Plan
            import pf.Pnpm

            plan : Plan
            plan = {
                outputs: Pnpm.workspace({
                    node: Node.release("24.9.0", Musl),
                    install_scripts: Build.ready({ env: [{ name: "npm_config_listed_module", value: Build.input_path("given/module") }], inputs: [Build.text(" with a module", "given/module")] }),
                    root: [Pnpm.command("ran", ["--silent", "start"], {})],
                }),
            }
            """))
        ten = json.loads((ROOT / 'examples/pnpm/package.json').read_text())['packageManager']
        listed, everything = 'listed ran offline with a module', 'dangerouslyAllowAllBuilds: true\n'
        for pnpm, before, settings, expected in [
                (ten, '', 'onlyBuiltDependencies: ["listed"]\n', listed),
                (ten, '', everything, ''),
                ('pnpm@12.30.1', PNPM_12_PIN, 'allowBuilds:\n  "listed@file:listed": true\n  "other@file:other": false\n', listed),
                ('pnpm@12.30.1', PNPM_12_PIN, everything, None)]:
            (repo / 'package.json').write_text(json.dumps({
                'packageManager': pnpm, 'dependencies': {'listed': 'file:listed', 'other': 'file:other'},
                # The project's own hook does not run either.
                'scripts': {'prepare': 'exit 1', 'start': 'for name in listed other; do cat node_modules/$name/ran.txt 2>/dev/null || true; done'}}))
            (repo / 'pnpm-workspace.yaml').write_text('packages: []\n' + settings)
            (repo / 'pnpm-lock.yaml').write_text(before + locked)
            log = self.cli('build', cwd=repo, code=1 if expected is None else 0)
            if expected is None:
                self.assertIn('ERR_PNPM_IGNORED_BUILDS', log)
            else:
                self.assertEqual((repo / log.split('artifact //workspace/.:run:ran/log: ')[1].splitlines()[0]).read_text(), expected)

    def test_elm_lock(self):
        # `six lock` records what the plan downloads, and other builds refuse to.
        repo = self.work / 'elm'
        repo.mkdir()
        versions = {'elm/json': '1.1.4', 'elm/core': '1.0.5'}
        (repo / 'elm.json').write_text(json.dumps({'type': 'application', 'source-directories': ['../x/src'], 'elm-version': '0.19.1', 'dependencies': {'direct': versions, 'indirect': {}}}))
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Elm
            import pf.Plan

            plan : Plan
            plan = { outputs: [Build.target({ name: "//elm", group: "runtime", outputs: ["home"] }, Elm.home({ name: "//elm:home", group: "elm", projects: ["elm.json"], extra: ["elm/json@1.1.3"], node: Build.ready("node.lock") }))] }
            """))
        lock = repo / 'six.lock'
        self.assertIn('six.lock has no hash for it; run `six lock`', self.cli('build', cwd=repo, code=1))
        self.assertFalse(lock.exists())
        self.cli('lock', cwd=repo)
        text = lock.read_text()
        self.assertEqual([line.split(' ')[1] for line in text.splitlines()], [
            f'https://codeload.github.com/elm/{name}/legacy.zip/refs/tags/{version}' for name, version in [('core', '1.0.5'), ('json', '1.1.3'), ('json', '1.1.4')]])
        log = self.cli('build', cwd=repo)
        self.assertNotIn('building //elm:home', log)
        packages = repo / log.split('artifact //elm:home/home: ')[1].splitlines()[0] / '0.19.1/packages'
        self.assertEqual(json.loads((packages / 'elm/json/1.1.3/elm.json').read_text())['version'], '1.1.3')
        # Elm reads names by length, then the newest version before the others.
        self.assertEqual((packages / 'registry.dat').read_bytes(),
                         (3).to_bytes(8, 'big') + (2).to_bytes(8, 'big') + b'\x03elm\x04core\x01\x00\x05' + bytes(8) + b'\x03elm\x04json\x01\x01\x04' + (1).to_bytes(8, 'big') + b'\x01\x01\x03')
        # A later run adds what is missing, and never replaces a hash.
        lines = text.splitlines(True)
        lock.write_text(lines[0])
        self.cli('lock', cwd=repo)
        self.assertEqual(lock.read_text(), text)
        wrong = ('0' if text[0] != '0' else '1') + text[1:]
        lock.write_text(wrong)
        self.assertIn('SourceChecksumMismatch', self.cli('lock', cwd=repo, code=1))
        self.assertEqual(lock.read_text(), wrong)

    def test_pub(self):
        self.reuse_oils()
        # A workspace member, a `path:` package, and hosted packages.
        repo = self.work / 'pub'
        lock = '# Generated by pub\npackages:\n'
        for row in textwrap.dedent("""\
            async 2.13.1 e2eb0491ba5ddb6177742d2da23904574082139b07c1e33b8503b9f46f3e1a37
            boolean_selector 2.1.2 8aab1771e1243a5063b8b0ff68042d67334e3feab9e95b9490f9a6ebf73b42ea
            collection 1.19.1 2f5709ae4d3d59dd8f7cd309b4e023046b57d8a6c82130785d2b0e5868084e76
            matcher 0.12.16+1 d2323aa2060500f906aa31a895b4030b6da3ebdcc5619d14ce1aada65cd161cb
            meta 1.19.0 307249ce4ff29d58a18e97f6345f539382eb9c9c29ecda628900f31de0443dd9
            path 1.9.1 75cca69d1490965be98c73ceaea117e8a04dd21217b37b292c9ddbec0d955bc5
            source_span 1.10.2 56a02f1f4cd1a2d96303c0144c93bd6d909eea6bee6bf5a0e0b685edbd4c47ab
            stack_trace 1.12.2 277654b3034d17ac6f9f1cb5595db011b1d5d41e8806866db28e0abaa101c490
            stream_channel 2.1.4 969e04c80b8bcdf826f8f16579c7b14d780458bd97f56d107d3950fdbeef059d
            string_scanner 1.4.1 921cd31725b72fe181906c6a94d987c78e3b98c2e205b397ea399d4054872b43
            term_glyph 1.2.2 7f554798625ea768a7518313e58f83891c7f5024f88e46e7182a4558850a4b8e
            test_api 0.7.16 66fba8bafcac29831bcc317f93836447cdf6dc24da57d773d0be5665f5d8d544
            """).splitlines():
            name, version, digest = row.split(' ')
            kind = '"direct main"' if name == 'matcher' else 'transitive'
            lock += f'  {name}:\n    dependency: {kind}\n    description:\n      name: {name}\n      sha256: "{digest}"\n      url: "https://pub.dev"\n    source: hosted\n    version: "{version}"\n'
        lock += '  shout:\n    dependency: "direct main"\n    description:\n      path: "vendor/shout"\n      relative: true\n    source: path\n    version: "0.0.0"\nsdks:\n  dart: ">=3.11.0 <4.0.0"\n'
        spec = 'environment:\n  sdk: ^3.6.0\n'
        files = {
            'pubspec.yaml': f'name: app\n{spec}workspace:\n  - packages/greeting\ndependencies:\n  greeting: any\n  shout:\n    path: vendor/shout\n  matcher: 0.12.16+1\n',
            'pubspec.lock': lock,
            'bin/app.dart': "import 'package:greeting/greeting.dart';\nimport 'package:matcher/matcher.dart';\nimport 'package:shout/shout.dart';\nvoid main() { if (equals(1).matches(1, {})) print(shout(greet())); }\n",
            'packages/greeting/pubspec.yaml': f'name: greeting\n{spec}resolution: workspace\ndependencies:\n  path: 1.9.1\n',
            'packages/greeting/lib/greeting.dart': "import 'package:path/path.dart';\nString greet() => join('hello', 'world');\n",
            'packages/greeting/bin/say.dart': "import 'dart:io';\nvoid main(List<String> args) { print(args); File('made/out.txt')..createSync(recursive: true)..writeAsStringSync('made'); }\n",
            'vendor/shout/pubspec.yaml': f'name: shout\n{spec}',
            'vendor/shout/lib/shout.dart': 'String shout(String text) => text.toUpperCase();\n',
            'plan.roc': textwrap.dedent("""\
                app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Plan
                import pf.Pub

                sdk = Pub.dart({ version: "3.14.5", amd64: "c12faf4e7179d93dc156380066e5a7065bbc31e5ad2118e6f0747c25402d6dad", arm64: "01ba312da655bfdbf22792b25bf2608ca110a34f28fd3d9820597ea362f97eb8" })

                project = Pub.workspace({ name: "//pub", root: "", sdk, sources: ["packages/greeting/pubspec.yaml", "packages/greeting/lib", "vendor/shout"], plugins: [] })

                run = |name, directory, argv, sources| project.and_then(|workspace| Pub.run(workspace, { name, group: "pub", directory, argv, sources, inputs: [], outputs: ["made"] }))

                plan : Plan
                plan = {
                    outputs: [
                    \tBuild.target({ name: "//app", group: "runtime", outputs: ["log"] }, run("//pub:app", "", ["dart", "run", "bin/app.dart"], ["bin"])),
                    \tBuild.target({ name: "//say", group: "runtime", outputs: ["log", "files"] }, run("//pub:say", "packages/greeting", ["dart", "run", "bin/say.dart", "a b", "it's"], ["packages/greeting"])),
                    ],
                }
                """),
        }
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        self.cli('build', cwd=repo)
        # What a local `dart` or an earlier command left is not an input.
        for path in ['packages/greeting/.dart_tool/stale', 'packages/greeting/made/out.txt']:
            (repo / path).parent.mkdir(parents=True)
            (repo / path).write_text('stale')
        log = self.cli('build', cwd=repo)
        self.assertNotIn('building //pub', log)
        result = lambda output: (repo / log.split(f'artifact {output}: ')[1].splitlines()[0])
        self.assertEqual(result('//pub:app/log').read_text(), 'HELLO/WORLD\n')
        self.assertEqual(result('//pub:say/log').read_text(), "[a b, it's]\n")
        self.assertEqual((result('//pub:say/files') / 'made/out.txt').read_text(), 'made')
        # Only the command that reads a file runs again.
        (repo / 'bin/app.dart').write_text(files['bin/app.dart'].replace('shout(greet())', 'greet()'))
        log = self.cli('build', cwd=repo)
        self.assertIn('building //pub:app', log)
        self.assertNotIn('building //pub:say', log)
        # Pub refuses a lockfile that does not fit, and Six a wrong archive.
        (repo / 'pubspec.yaml').write_text(files['pubspec.yaml'].replace('0.12.16+1', '0.12.17'))
        self.cli('build', cwd=repo, code=1)
        (repo / 'pubspec.yaml').write_text(files['pubspec.yaml'])
        for old, wrong, message in [
            ('75cca69d', '00cca69d', 'SourceChecksumMismatch'),
            ('https://pub.dev', 'https://pub.example', 'async comes from https://pub.example'),
            ('source: hosted', 'source: git', 'async has the source git, which Six cannot download'),
            ('source: path', 'source: sdk', 'shout is part of Flutter'),
        ]:
            (repo / 'pubspec.lock').write_text(lock.replace(old, wrong, 1))
            self.assertIn(message, self.cli('build', cwd=repo, code=1))

    def test_pub_plugins(self):
        self.reuse_oils()
        # The analyzer runs a plugin, whose packages are not in pubspec.lock.
        repo = self.work / 'plugins'
        pins = [row.split(' ') for row in textwrap.dedent("""\
            _fe_analyzer_shared 112.0.0 382eb47d696a0c17fe583f2542aa5492e0d52573c817d9e3ad626a02844e5a4e
            analysis_server_plugin 0.3.27 ebffc6cd865b3957ab1a149d956cd4ea5ce85d7f7b1976066c89aa9872173365
            analyzer 14.8.0 6efeb296e805e7e4b67d1685193ffb6a34eb39486b16bdfc8e38b31e59ccb946
            analyzer_plugin 0.14.21 27c18c8f871d9deb1069d57c55e74884a4b48bf6b2226f73148da5da588d7e64
            args 2.7.0 d0481093c50b1da8910eb0bb301626d4d8eb7284aa739614d2b394ee09e3ea04
            async 2.13.1 e2eb0491ba5ddb6177742d2da23904574082139b07c1e33b8503b9f46f3e1a37
            collection 1.19.1 2f5709ae4d3d59dd8f7cd309b4e023046b57d8a6c82130785d2b0e5868084e76
            convert 3.1.2 b30acd5944035672bc15c6b7a8b47d773e41e2f17de064350988c5d02adb1c68
            crypto 3.0.8 e3626ae6270383c9e3a549f34c9e4cd26c09ae6a9adaab2bf4737a00340efdc4
            dart_style 3.1.14 a0e4f65339b31eb6a9e6a12e14b4682a48d46fbc54a82f4a702396fbdbac63a7
            file 7.0.1 a3b4f84adafef897088c160faf7dfffb7696046cb13ae90b508c2cbc95d3b8d4
            glob 2.2.0 218aeb56050c714f62a3182775320dfa04602b55074873e24e31bbd39bda96fb
            meta 1.19.0 307249ce4ff29d58a18e97f6345f539382eb9c9c29ecda628900f31de0443dd9
            package_config 3.0.0 ffcf4cf3d6c0b74ac43708d9f56625506e8a68aa935abe9d267a7330f320eb5d
            path 1.9.1 75cca69d1490965be98c73ceaea117e8a04dd21217b37b292c9ddbec0d955bc5
            pub_semver 2.2.1 261236774e8b1d69cfc6b9eabbc96c40f25e7a2d6b171f3385d4f65d5734fb24
            source_span 1.10.2 56a02f1f4cd1a2d96303c0144c93bd6d909eea6bee6bf5a0e0b685edbd4c47ab
            string_scanner 1.4.1 921cd31725b72fe181906c6a94d987c78e3b98c2e205b397ea399d4054872b43
            term_glyph 1.2.2 7f554798625ea768a7518313e58f83891c7f5024f88e46e7182a4558850a4b8e
            typed_data 1.4.0 f9049c039ebfeb4cf7a7104a675823cd72dba8297f264b6637062516699fa006
            watcher 1.2.1 1398c9f081a753f9226febe8900fce8f7d0a67163334e1c94a2438339d79d635
            yaml 3.1.4 f67cdd8e07d3c6329146aaef1ba043542b3134c12489f553ca9a7435d1068aea
            yaml_edit 2.2.4 07c9e63ba42519745182b88ca12264a7ba2484d8239958778dfe4d44fe760488
            """).splitlines()]
        pins = [f'\t\t{{ name: "{name}", version: "{version}", sha256: "{digest}" }},\n' for name, version, digest in pins]
        spec = 'environment:\n  sdk: ^3.6.0\n'
        plan = textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pub

            project = Pub.workspace({
            \tname: "//plugins",
            \troot: "",
            \tsdk: Pub.dart({ version: "3.14.5", amd64: "c12faf4e7179d93dc156380066e5a7065bbc31e5ad2118e6f0747c25402d6dad", arm64: "01ba312da655bfdbf22792b25bf2608ca110a34f28fd3d9820597ea362f97eb8" }),
            \tsources: [],
            \tplugins: [
            PINS\t],
            })

            plan : Plan
            plan = {
                outputs: [
                \tBuild.target(
                \t\t{ name: "//lint", group: "runtime", outputs: ["log"] },
                \t\tproject.and_then(|workspace| Pub.run(workspace, { name: "//plugins:analyze", group: "pub", directory: "", argv: ["dart", "analyze", "bin"], sources: ["bin", "vendor", "analysis_options.yaml"], inputs: [], outputs: [] })),
                \t),
                ],
            }
            """)
        files = {
            'pubspec.yaml': f'name: app\n{spec}',
            'pubspec.lock': 'packages: {}\nsdks:\n  dart: ">=3.6.0 <4.0.0"\n',
            'analysis_options.yaml': 'plugins:\n  probe:\n    path: vendor/probe\n',
            'bin/app.dart': 'void main() {}\n',
            'vendor/probe/pubspec.yaml': f'name: probe\n{spec}dependencies:\n  analysis_server_plugin: any\n  analyzer: any\n',
            'vendor/probe/lib/main.dart': textwrap.dedent("""\
                import 'package:analysis_server_plugin/plugin.dart';
                import 'package:analysis_server_plugin/registry.dart';
                import 'package:analyzer/analysis_rule/analysis_rule.dart';
                import 'package:analyzer/analysis_rule/rule_context.dart';
                import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
                import 'package:analyzer/dart/ast/ast.dart';
                import 'package:analyzer/dart/ast/visitor.dart';
                import 'package:analyzer/error/error.dart';

                final plugin = Probe();

                class Probe extends Plugin {
                  @override
                  String get name => 'probe';
                  @override
                  void register(PluginRegistry registry) => registry.registerWarningRule(Rule());
                }

                class Rule extends AnalysisRule {
                  static const code = LintCode('probe_rule', 'The plugin ran');
                  Rule() : super(name: 'probe_rule', description: '');
                  @override
                  LintCode get diagnosticCode => code;
                  @override
                  void registerNodeProcessors(RuleVisitorRegistry registry, RuleContext context) => registry.addCompilationUnit(this, Visitor(this));
                }

                class Visitor extends SimpleAstVisitor<void> {
                  Visitor(this.rule);
                  final Rule rule;
                  @override
                  void visitCompilationUnit(CompilationUnit node) => rule.reportAtNode(node);
                }
                """),
            'plan.roc': plan.replace('PINS', ''.join(pins)),
        }
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        report = repo / self.cli('build', cwd=repo).split('artifact //plugins:analyze/log: ')[1].splitlines()[0]
        self.assertIn('The plugin ran - probe_rule', report.read_text())
        # The analyzer alone would pass without a plugin that it cannot load.
        (repo / 'plan.roc').write_text(plan.replace('PINS', ''.join(pin for pin in pins if '"glob"' not in pin)))
        log = self.cli('build', cwd=repo, code=1)
        self.assertIn('could not load the plugins in analysis_options.yaml', log)
        self.assertRegex(log, r'depends on glob\b')

    def test_pnpm_local_paths(self):
        self.reuse_oils()
        repo = self.work / 'local'
        manifests = {
            '.': {'name': 'root', 'packageManager': json.loads((ROOT / 'examples/pnpm/package.json').read_text())['packageManager'],
                  'scripts': {'all': 'cat packages/*/dist/out.txt'}},
            'packages/app': {'name': 'app', 'version': '1.0.0', 'dependencies': {'dir': 'file:../../vendor/dir', 'tool': 'workspace:*'},
                             'scripts': {'build': 'mkdir dist && { tool; cat node_modules/dir/lib/a.txt $(realpath node_modules/dir)/../linked/alias.txt; ls node_modules/dir/lib; } > dist/out.txt'}},
            'packages/other': {'name': 'other', 'version': '1.0.0', 'dependencies': {'tar': 'file:../../vendor/tar.tgz', 'is-number': '6.0.0'},
                               'scripts': {'build': 'mkdir dist && { cat node_modules/tar/c.txt; head -1 node_modules/is-number/index.js; } > dist/out.txt'}},
            'packages/tool': {'name': 'tool', 'version': '1.0.0', 'bin': 'bin/tool.sh'},
            'vendor/dir': {'name': 'dir', 'version': '1.0.0', 'files': ['lib'], 'dependencies': {'linked': 'link:vendor/linked'}},
            'vendor/linked': {'name': 'linked', 'version': '1.0.0'},
        }
        patch = 'diff --git a/index.js b/index.js\n--- a/index.js\n+++ b/index.js\n@@ -1,1 +1,2 @@\n+// patched\n /*!\n'
        files = {f'{path}/package.json': json.dumps(manifest) for path, manifest in manifests.items()}
        files |= {
            'pnpm-workspace.yaml': 'packages:\n  - packages/*\npatchedDependencies:\n  is-number@6.0.0: patches/n.patch\n',
            'patches/n.patch': patch,
            'packages/tool/bin/tool.sh': '#!/bin/sh\necho tool ran\n',
            'vendor/dir/lib/a.txt': 'a1\n',
            'vendor/dir/notes.txt': 'not packed\n',
            'vendor/linked/note.txt': 'l1\n',
        }
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, body in {'package.json': b'{"name":"tar","version":"1.0.0"}', 'c.txt': b'c1\n'}.items():
                info = tarfile.TarInfo('package/' + name)
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
        # pnpm drops every link in a `file:` directory. A member keeps its own.
        for name, target in {'in': 'a.txt', 'out': '../../linked/note.txt', 'abs': '/etc/passwd', 'gone': 'missing'}.items():
            (repo / 'vendor/dir/lib' / name).symlink_to(target)
        (repo / 'packages/tool/bin/tool.sh').rename(repo / 'packages/tool/tool.sh')
        (repo / 'packages/tool/bin/tool.sh').symlink_to('../tool.sh')
        (repo / 'vendor/linked/alias.txt').symlink_to('note.txt')
        (repo / 'vendor/tar.tgz').write_bytes(data.getvalue())
        sri = 'sha512-' + base64.b64encode(hashlib.sha512(data.getvalue()).digest()).decode()
        number = re.search(r'is-number@6.0.0:\n    resolution: (.*)', (ROOT / 'examples/pnpm/pnpm-lock.yaml').read_text())[1]
        # As pnpm 10.27 writes it.
        lock = textwrap.dedent("""\
            lockfileVersion: '9.0'

            settings:
              autoInstallPeers: true
              excludeLinksFromLockfile: false

            patchedDependencies:
              is-number@6.0.0:
                hash: HASH
                path: patches/n.patch

            importers:

              .: {}

              packages/app:
                dependencies:
                  dir:
                    specifier: file:../../vendor/dir
                    version: file:vendor/dir
                  tool:
                    specifier: workspace:*
                    version: link:../tool

              packages/other:
                dependencies:
                  is-number:
                    specifier: 6.0.0
                    version: 6.0.0(patch_hash=HASH)
                  tar:
                    specifier: file:../../vendor/tar.tgz
                    version: file:vendor/tar.tgz

              packages/tool: {}

            packages:

              dir@file:vendor/dir:
                resolution: {directory: vendor/dir, type: directory}

              is-number@6.0.0:
                resolution: NUMBER

              tar@file:vendor/tar.tgz:
                resolution: {integrity: SRI, tarball: file:vendor/tar.tgz}
                version: 1.0.0

            snapshots:

              dir@file:vendor/dir:
                dependencies:
                  linked: link:vendor/linked

              is-number@6.0.0(patch_hash=HASH): {}

              tar@file:vendor/tar.tgz: {}
            """).replace('HASH', hashlib.sha256(patch.encode()).hexdigest()).replace('SRI', sri).replace('NUMBER', number)
        (repo / 'pnpm-lock.yaml').write_text(lock)
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan
            import pf.Pnpm

            all = Pnpm.install({
                name: "//local",
                group: "x",
                root: "",
                node: Build.ready("node.lock"),
                config: ["pnpm-workspace.yaml", "patches/n.patch"],
                sources: [],
                scripts: ["build"],
                outputs: ["dist"],
                env: [],
            }).and_then(|workspace| Pnpm.run(workspace, { name: "//local:all", group: "x", member: ".", args: ["--silent", "all"], modules: Shared, sources: [], inputs: [], outputs: [] }))

            plan : Plan
            plan = { outputs: [Build.target({ name: "//all", group: "runtime", outputs: ["log"] }, all)] }
            """))

        def build():
            log = self.cli('build', cwd=repo)
            text = (repo / log.split('artifact //local:all/log: ')[1].splitlines()[0]).read_text()
            return set(re.findall(r'^building //local(\S+)', log, re.M)), text

        self.assertEqual(build()[1], 'tool ran\na1\nl1\na.txt\nc1\n// patched\n')
        # An edit that pnpm would not pack changes nothing after the install.
        (repo / 'vendor/dir/notes.txt').write_text('still not packed\n')
        self.assertEqual(build()[0], {':install'})
        # Only the member that reaches a linked directory sees its edits.
        (repo / 'vendor/linked/note.txt').write_text('l2\n')
        ran, text = build()
        self.assertEqual((ran, 'l2' in text), ({':install', '/packages/app:build', ':all'}, True))
        (repo / 'vendor/dir/lib/a.txt').write_text('a2\n')
        self.assertIn('a2', build()[1])
        # Installing needs a member's executables, but none of its other files.
        (repo / 'packages/tool/readme.txt').write_text('')
        self.assertEqual(build()[0], {'/packages/tool:bin', '/packages/tool:build', '/packages/app:build', ':all'})
        (repo / 'vendor/tar.tgz').write_bytes(data.getvalue() + b'\0')
        self.assertIn('ERR_PNPM_TARBALL_INTEGRITY', self.cli('build', cwd=repo, code=1))
        for old, new in [('directory: vendor/dir', 'directory: ../outside'), ('linked: link:vendor/linked', 'linked: link:../outside'),
                         ('linked: link:vendor/linked', 'linked: link:/etc'), ('tarball: file:vendor/tar.tgz', 'tarball: file:../tar.tgz'),
                         ('version: link:../tool', 'version: link:../../../tool')]:
            self.assertIn(old, lock)
            (repo / 'pnpm-lock.yaml').write_text(lock.replace(old, new))
            self.assertIn('which is outside the workspace', self.cli('build', cwd=repo, code=1), new)

    def test_fetch(self):
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w:gz') as tar:
            info = tarfile.TarInfo('kit-1/inner/data.txt')
            info.size = 4
            tar.addfile(info, io.BytesIO(b'tree'))
        files = {'/data.txt': b'pinned', '/moved.txt': '/data.txt', '/kit.tgz': archive.getvalue()}
        _, env, base, requests = self.https(files)
        pin = lambda path: hashlib.sha256(files[path]).hexdigest()
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            get = |name, path, sha256, unpack| Build.fetch({ name, group: "x", url: "BASE${path}", digest: Sha256(sha256), unpack })

            data = |name, path| get(name, path, "DATA", File)

            cat = |name, group, paths, inputs| Build.task(name, group, Capture({
                toolchain: "node.lock",
                argv: ["/bin/cat"].concat(paths),
                env: [],
                inputs,
                output: "text",
            }))

            show = |name, source| cat(name, "x", ["in"], [Build.artifact(source, "source", "in")])

            choose = |name, group, origins, next| Build.target(
                { name, group, outputs: ["text"] },
                Build.read_source("path.txt", |path| Ok(path)).and_then(next).with_origins(origins),
            )

            fetching = |path| data("//file", path).and_then(|file| show("//shown", file))

            static = data("//static", "/data.txt")

            kit = get("//kit", "/kit.tgz", "KIT", TarGz({ strip: 1 }))

            wrong = get("//wrong", "/data.txt", "KIT", File)

            moved = data("//moved", "/moved.txt")

            plan : Plan
            plan = {
                outputs: [
                    static,
                    kit,
                    wrong,
                    moved,
                    static.and_then(|file| kit.and_then(|tree| cat("//use", "use", ["in", "kit/inner/data.txt", "kit/note"], [
                        Build.artifact(file, "source", "in"),
                        Build.artifact(tree, "source", "kit"),
                        Build.text("+text", "kit/note"),
                    ]))),
                    wrong.and_then(|file| Build.group("//wrong-digest", "wrong", [file])),
                    moved.and_then(|file| Build.group("//redirect", "redirect", [file])),
                    choose("//chosen", "chosen", ["BASE"], fetching),
                    choose("//undeclared", "undeclared", [], fetching),
                    choose("//prefix", "prefix", ["PREFIX"], fetching),
                    choose("//widen", "widen", [], |_| choose("//inner", "x", ["BASE"], fetching)),
                    choose("//declared", "declared", [], |_| static.and_then(|file| show("//again", file))),
                ],
            }
            """).replace('PREFIX', base[:-1]).replace('BASE', base).replace('DATA', pin('/data.txt')).replace('KIT', pin('/kit.tgz')))
        (self.work / 'path.txt').write_text('/data.txt')
        log = self.cli('build', 'use', env=env)
        result = self.work / log.split('artifact //use/text: ')[1].splitlines()[0]
        self.assertEqual(result.read_text(), 'pinnedtree+text')
        self.assertEqual(sorted(requests), ['/data.txt', '/kit.tgz'])

        # The digest names the source, so a chosen graph reuses the cached one.
        self.assertIn('cache hit //file', self.cli('build', 'chosen', env=env))
        # The plan already states this one, so no origin needs declaring. `//shown`
        # is the same action, so its result serves here too.
        self.assertIn('cache hit //again', self.cli('build', 'declared', env=env))
        self.assertEqual(len(requests), 2)

        for group in ('undeclared', 'prefix', 'widen'):
            self.assertIn('UndeclaredOrigin', self.cli('build', group, env=env, code=1))
        self.assertEqual(len(requests), 2)
        for corrupt in self.shared.glob(f'sources/{pin("/data.txt")}'):
            corrupt.write_bytes(b'corrupt')
        self.assertIn('fetched //file', self.cli('build', 'chosen', env=env))
        shutil.rmtree(self.shared / 'sources')
        for group, reason in [('wrong', 'SourceChecksumMismatch'), ('redirect', 'SourceFetchFailed')]:
            self.assertIn(reason, self.cli('build', group, env=env, code=1))
        self.assertEqual(list((self.shared / 'sources').iterdir()), [])

        # A link to a file or directory of the archive becomes a copy, even if
        # that comes later or has such a link itself.
        good = pin('/kit.tgz')
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w:gz') as tar:
            for name, link in [('kit-1/twin', 'a'), ('kit-1/inner/data.txt', './../a/link'), ('kit-1/a/link', '../run')]:
                info = tarfile.TarInfo(name)
                info.type, info.linkname = tarfile.SYMTYPE, link
                tar.addfile(info)
            info = tarfile.TarInfo('kit-1/run')
            info.size, info.mode = 6, 0o755
            tar.addfile(info, io.BytesIO(b'linked'))
        files['/kit.tgz'] = archive.getvalue()
        self.plan.write_text(self.plan.read_text().replace(good, pin('/kit.tgz')))
        good = pin('/kit.tgz')
        log = self.cli('build', 'use', env=env)
        self.assertEqual((self.work / log.split('artifact //use/text: ')[1].splitlines()[0]).read_text(), 'pinnedlinked+text')
        copy = self.shared / f'sources/{good}-1/inner/data.txt'
        self.assertFalse(copy.is_symlink())
        self.assertTrue(os.access(copy, os.X_OK))
        twin = self.shared / f'sources/{good}-1/twin'
        self.assertFalse(twin.is_symlink())
        self.assertEqual((twin / 'link').read_text(), 'linked')
        self.assertEqual(sorted(Path(f'{self.shared}/sources/{good}-1.exec').read_text().split()), ['a/link', 'inner/data.txt', 'run', 'twin/link'])

        # An archive can neither write outside its tree nor link to anything else.
        for name, link, reason in [('kit-1/../evil', '', 'InvalidPath'), *(('kit-1/a/link', to, 'UnsupportedArchiveEntry') for to in ('gone', 'link', '.', '../../kit-1/a', '/etc/passwd'))]:
            archive = io.BytesIO()
            with tarfile.open(fileobj=archive, mode='w:gz') as tar:
                info = tarfile.TarInfo(name)
                info.type, info.linkname = tarfile.SYMTYPE if link else tarfile.REGTYPE, link
                tar.addfile(info)
            files['/kit.tgz'] = archive.getvalue()
            self.plan.write_text(self.plan.read_text().replace(good, pin('/kit.tgz')))
            good = pin('/kit.tgz')
            self.assertIn(reason, self.cli('build', 'use', env=env, code=1))
            self.assertFalse((self.shared / f'sources/{good}-1').exists())

    def test_private_downloads(self):
        # Git's login for a host goes with each request, and Six asks Git once.
        user, password = 'me', 'to"k\\en'
        basic = 'Basic ' + base64.b64encode(f'{user}:{password}'.encode()).decode()
        files = {'/private/data.txt': b'secret', '/private/more.txt': b'more', '/open.txt': b'open'}
        server, env, base, requests = self.https(files, basic)
        helper = self.work / 'helper'
        config = self.work / 'gitconfig'
        config.write_text(f'[credential "{base}"]\n\thelper = {helper}\n')
        env |= {'GIT_CONFIG_GLOBAL': str(config), 'GIT_CONFIG_NOSYSTEM': '1'}
        asked = self.work / 'asked'

        def write(password):
            helper.write_text(f"#!/bin/sh\necho \"$1\" >>{asked}\ncat <<'END'\nusername={user}\npassword={password}\nEND\n")
            helper.chmod(0o755)

        def plan(*paths):
            self.plan.write_text(textwrap.dedent("""\
                app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Plan

                plan : Plan
                plan = { outputs: [FETCHES] }
                """).replace('FETCHES', ', '.join(
                f'Build.fetch({{ name: "//file{path}", group: "file", url: "{base}{path}", digest: Sha256("{hashlib.sha256(files[path]).hexdigest()}"), unpack: File }})' for path in paths)))

        # A refused login does not keep public files from downloading, and a
        # refusal is not worth repeating.
        write('wrong')
        plan('/open.txt')
        self.cli('build', 'file', env=env)
        self.assertEqual(len(requests), 2)
        plan('/private/data.txt', '/private/more.txt')
        self.assertIn('SourceFetchFailed', self.cli('build', 'file', env=env, code=1))
        asked.unlink()
        requests.clear()
        write(password)
        log = self.cli('build', 'file', env=env)
        self.assertEqual(log.count('fetched //file'), 2)
        self.assertNotIn(password, log)
        self.assertEqual((asked.read_text(), len(requests)), ('get\n', 2))
        # Without a login, it fails instead of asking for one.
        shutil.rmtree(self.shared / 'sources')
        config.write_text('')
        # Events say why, and curl prints nothing beside them.
        log = self.cli('build', 'file', '--json', env=env, code=1, brief=True)
        failures = [e for e in map(json.loads, log.splitlines()) if e['event'] == 'finished']
        self.assertEqual([e['error'] for e in failures], ['SourceFetchFailed'] * 2)
        for failure in failures:
            self.assertRegex(failure['detail'], r'(?m)^curl: \(22\) .*404')

    def test_shared_downloads(self):
        # Downloads that are ready together share a curl process. Each still has
        # its own login, retries and result.
        basic = 'Basic ' + base64.b64encode(b'me:hunter2').decode()
        first = ['/0']  # A redirect, which fails.
        files = {f'/{i}': f'file {i}'.encode() for i in range(20)}
        served = files | {'/flaky': lambda: first.pop() if first else b'flaky', '/private/data': b'private', '/moved': '/0', '/wrong': b'other bytes'}
        wanted = files | {'/flaky': b'flaky', '/private/data': b'private', '/moved': b'moved', '/wrong': b'right bytes', '/missing': b'missing'}
        _, env, base, requests = self.https(served, basic)
        helper, config, runs = self.work / 'helper', self.work / 'gitconfig', self.work / 'runs'
        helper.write_text("#!/bin/sh\nprintf 'username=me\\npassword=hunter2\\n'\n")
        config.write_text(f'[credential "{base}"]\n\thelper = {helper}\n')
        curl = self.work / 'bin/curl'
        curl.parent.mkdir()
        curl.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >>{runs}\nexec {shutil.which("curl")} "$@"\n')
        for script in (helper, curl):
            script.chmod(0o755)
        env |= {'GIT_CONFIG_GLOBAL': str(config), 'GIT_CONFIG_NOSYSTEM': '1', 'PATH': f"{curl.parent}:{os.environ['PATH']}"}

        def build(paths, code=0):
            self.plan.write_text(textwrap.dedent("""\
                app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

                import pf.Build
                import pf.Plan

                plan : Plan
                plan = { outputs: [FETCHES] }
                """).replace('FETCHES', ', '.join(
                f'Build.fetch({{ name: "//file{path}", group: "file", url: "{base}{path}", digest: Sha256("{hashlib.sha256(wanted[path]).hexdigest()}"), unpack: File }})' for path in paths)))
            requests.clear()
            runs.write_text('')
            events = [json.loads(line) for line in self.cli('build', 'file', '--json', env=env, code=code, brief=True).splitlines()]
            names = {e['id']: e['name'].removeprefix('//file') for e in events if e['event'] == 'task'}
            return {names[e['id']]: e for e in events if e['event'] == 'finished'}, runs.read_text().splitlines()

        done, ran = build([*files, '/private/data'])
        self.assertEqual(len(done), 21)
        self.assertEqual((len(ran), len(requests)), (1, 21), ran)
        self.assertNotIn('hunter2', ran[0])
        for path in files:
            self.assertEqual((self.work / done[path]['outputs'][0]['path']).read_bytes(), files[path])

        # One bad file does not harm the others, and only it is asked for again.
        shutil.rmtree(self.shared / 'sources')
        done, ran = build([*files, '/flaky', '/private/data', '/moved', '/wrong', '/missing'], code=1)
        self.assertEqual({path: e['error'] for path, e in done.items() if 'error' in e},
                         {'/moved': 'SourceFetchFailed', '/wrong': 'SourceChecksumMismatch', '/missing': 'SourceFetchFailed'})
        self.assertRegex(done['/moved']['detail'], r'(?m)^curl: \(47\) ')
        self.assertRegex(done['/missing']['detail'], r'(?m)^curl: \(22\) .*404')
        self.assertEqual({path: requests.count(path) for path in ('/1', '/flaky', '/wrong', '/missing', '/moved')},
                         {'/1': 1, '/flaky': 2, '/wrong': 1, '/missing': 2, '/moved': 4})
        self.assertFalse(list((self.shared / 'work').iterdir()))

        # A curl that cannot report each file still works, one process per file.
        shutil.rmtree(self.shared / 'sources')
        curl.write_text(curl.read_text().replace('exec', 'case "$*" in *--parallel*) exit 2;; esac\nexec'))
        done, ran = build(files)
        self.assertEqual((len(done), len(ran), len(requests)), (20, 21, 20))

    def test_windows_lock(self):
        # Linux refuses a Windows host's lock before downloading anything.
        self.plan.write_text(self.plan.read_text().replace('toolchain: "bootstrap.lock"', 'toolchain: "windows-x86_64.lock"'))
        self.assertIn('ToolchainNeedsWindowsHost', self.cli('build', 'self', code=1))
        self.assertFalse(list(TOOLCHAINS.glob('*/root/zig.exe')))

    def test_chosen_graphs(self):
        # Hold the chooser's data until unrelated work finishes.
        wrapper = self.work / 'bwrap'
        wrapper.write_text(f'''#!/bin/bash
case "$*" in
  *held.txt*)
    for i in {{1..200}}; do [[ -f .out/unrelated ]] && break; sleep .025; done
    [[ -f .out/unrelated ]] || exit 1;;
  *unrelated.txt*) touch .out/unrelated;;
esac
exec {shutil.which('bwrap')} "$@"
''')
        wrapper.chmod(0o755)
        env = dict(os.environ, PATH=f"{self.work}:{os.environ['PATH']}", SIX_JOBS='2')
        for name in ('held', 'unrelated', 'quick', 'a', 'b'):
            (self.work / f'{name}.txt').write_text(name)
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Plan

            cat = |name, group, inputs| Build.task(name, group, Capture({
                toolchain: "node.lock",
                argv: ["/bin/cat"].concat(inputs.map(|input| match input {
                    Source({ path, .. }) => path
                    Artifact({ path, .. }) => path
                    Text({ path, .. }) => path
                    Outline({ path, .. }) => path
                })),
                env: [],
                inputs,
                output: "text",
            }))

            file = |name| Build.source("${name}.txt", "${name}.txt")

            held = cat("//held", "share", [file("held")])

            read = |build| build.and_then(|built| Build.read(built, "text", |text| Ok(text)))

            choose = |name, group, next| Build.target({ name, group, outputs: ["text"] }, read(held).and_then(next))

            join = |name, group, builds| Build.all(builds).and_then(
                |parts| cat(name, group, parts.map_with_index(|part, i| Build.artifact(part, "text", i.to_str()))),
            )

            # Both choose //shared, and each has its own //local.
            pick = |name| choose("//pick-${name}", "share", |data| {
                shared = cat("//shared", "x", [file("a")])
                local = shared.and_then(|built| cat("//local", "x", [file(name), Build.artifact(built, "text", "shared")]))
                choose("//nested", "x", |again| if (again == data) join("//last", "x", [local]) else Build.fail("the data changed"))
            })

            # //held waits for //unrelated, which only the second branch chooses.
            branches = Build.target(
                { name: "//branches", group: "share", outputs: ["text"] },
                join("//joined", "x", [
                    read(held).and_then(|_| join("//after", "x", [choose("//inner", "x", |_| cat("//slow", "x", [file("b")]))])),
                    read(cat("//quick", "x", [file("quick")])).and_then(|_| cat("//unrelated", "x", [file("unrelated")])),
                ]),
            )

            # The choice repeats a target that it has already read.
            again = Build.target({ name: "//again", group: "share", outputs: ["text"] }, read(branches).and_then(|_| join("//twice", "x", [branches, branches])))

            grow : Str -> Build(Build.Built)
            grow = |name| choose(name, "deep", |_| grow("${name}+"))

            waits = cat("//waits", "x", [Build.artifact({ producer: "//cycle" }, "text", "text")])

            loop = cat("//loop", "x", [Build.artifact({ producer: "//loop" }, "text", "text")])

            stranger = cat("//stranger", "x", [Build.artifact({ producer: "//shared" }, "text", "text")])

            plan : Plan
            plan = {
                outputs: [
                    join("//both", "share", [pick("a"), pick("b")]),
                    branches,
                    again,
                    grow("//grow"),
                    waits,
                    choose("//cycle", "cycle", |_| waits),
                    choose("//self", "self-cycle", |_| loop),
                    choose("//clash", "clash", |_| cat("//held", "x", [file("b")])),
                    choose("//scope", "scope", |_| stranger),
                    choose("//refuse", "refuse", |data| Build.fail("refused ${data}")),
                    choose("//fan", "fan", |_| List.repeat("//twin", 40).fold(read(held).and_then(|_| held), |last, name| join(name, "x", [last, last]))),
                    choose("//wide", "wide", |_| join("//all", "x", List.repeat("x", 20000).map_with_index(
                        |_, i| cat("//leaf-${i.to_str()}", "x", [file("a")]),
                    ))),
                ],
            }
            """))
        log = self.cli('build', 'share', env=env)
        ran = {'shared': 1, 'local': 2, 'last': 2, 'slow': 1, 'unrelated': 1, 'after': 1, 'joined': 1}
        self.assertEqual({name: log.count(f'building //{name} ') for name in ran}, ran)
        for name, text in [('both', 'aaba'), ('joined', 'bunrelated'), ('twice', 'bunrelated' * 2)]:
            self.assertEqual((self.work / log.split(f'artifact //{name}/text: ')[1].splitlines()[0]).read_text(), text)
        warm = self.cli('build', 'share')
        self.assertNotIn('building //', warm)
        for group, reason in [('deep', 'GraphTooDeep'), ('cycle', 'DependencyCycle'), ('self-cycle', 'DependencyCycle'),
                              ('clash', 'DuplicateTaskName'), ('scope', '//stranger needs unknown task //shared'),
                              ('refuse', 'refused held'), ('wide', 'GraphTooLarge'),
                              ('fan', 'name the builds it repeats with Build.target')]:
            with self.subTest(group):
                self.assertIn(reason, self.cli('build', group, code=1))
        self.plan.write_text(self.plan.read_text().replace('outputs: [\n', 'outputs: [\n    read(held).and_then(|_| held),'))
        self.assertIn('name it with Build.target', self.cli('build', 'share', code=1))

    def test_workflows(self):
        plan = textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Ci
            import pf.Plan

            echo = |name, group| Build.task("//t:${name}", group, Capture({ toolchain: "node.lock", argv: ["/bin/echo", name], env: [], inputs: [], output: "text" }))

            site = echo("site", "runtime")

            # A job can wait for data that another task builds.
            chosen = echo("data", "x").and_then(|built| Build.read(built, "text", |text| Ok(text.trim()))).and_then(|text| echo("from-${text}", "x"))

            # Another build of the job can give that name to a different task.
            other = echo("data", "x").and_then(|built| Build.read(built, "text", |text| Ok(text.trim()))).and_then(|text| Build.group("//t:from-${text}", "x", [{ producer: "//t:data" }]))

            plan : Plan
            plan = {
                FIELDS
            }
            """)
        write = lambda *fields: self.plan.write_text(plan.replace('FIELDS', ', '.join(fields)))
        ran = lambda *args: sorted(re.findall(r'^(?:building|cache hit) //t:([\w-]+)', self.cli('build', *args), re.M))
        ci = 'Ci.workflow("ci", { on: [Push("main"), PullRequest], jobs: [Ci.job("lint", [echo("lint", "x")]), Ci.job("test", [chosen, other, site])] })'
        nightly = 'Ci.workflow("nightly", { on: [Schedule("0 6 * * *"), Push("main")], jobs: [Ci.job("lint", [echo("slow-lint", "x")])] })'
        write('outputs: [site]', f'workflows: [{ci}, {nightly}]')
        self.assertEqual(ran(), ['site'])
        self.assertEqual(ran('ci'), ['data', 'from-data', 'lint', 'site'])
        self.assertEqual(ran('ci/lint'), ['lint'])
        self.assertEqual(ran('ci/test'), ['data', 'from-data', 'site'])
        self.assertEqual(ran('nightly'), ['slow-lint'])
        self.assertEqual(ran('nightly/lint'), ['slow-lint'])
        listing = self.cli()
        for name in ('runtime', 'ci', 'ci/lint', 'ci/test', 'nightly', 'nightly/lint'):
            self.assertRegex(listing, rf'(?m)^{name} ')
        self.assertNotIn(':all', listing)
        self.assertNotIn('on:', listing)

        # CI names an event, and every workflow that lists it runs.
        # A job of one build goes by the name of what it built.
        event = lambda *args, code=0: self.cli('ci', *args, code=code)
        jobs = lambda log: re.findall(r'^✓ (\S+)', log, re.M)
        self.assertEqual(jobs(event('push', 'main')), ['t:lint', 'ci/test', 't:slow-lint'])
        self.assertEqual(jobs(event('pull_request')), ['t:lint', 'ci/test'])
        self.assertEqual(jobs(event('schedule', '0 6 * * *')), ['t:slow-lint'])
        self.assertIn('cache hit //t:slow-lint', event('push', 'main', '-v'))
        server = self.serve()
        self.assertEqual(event('push', 'next'), 'No workflow runs on push next.\n')
        self.assertEqual(jobs(event('pull_request')), ['t:lint', 'ci/test'])
        self.cli('stop')
        server.wait(timeout=5)
        self.assertEqual(event('push', 'next'), 'No workflow runs on push next.\n')
        for wrong in (['pul_request'], ['push'], ['push', ''], ['pull_request', 'main'], []):
            self.assertIn('usage:', event(*wrong, code=2))

        # Either field can be left out.
        write(f'workflows: [{ci}]')
        self.assertEqual(ran('ci/lint'), ['lint'])
        for fields, reason in [
            ((f'workflows: [{ci}, {ci}]',), 'two workflows named ci'),
            (('workflows: [Ci.workflow("ci", { on: [], jobs: [Ci.job("a", []), Ci.job("a", [])] })]',), 'the workflow ci has two jobs named a'),
            (('outputs: [echo("site", "ci")]', f'workflows: [{ci}]'), 'the workflow ci has the name of a group in outputs'),
        ]:
            write(*fields)
            self.assertIn(reason, self.cli('build', 'ci', code=1))

    def test_plan_replacement_and_recovery(self):
        server = self.serve()
        original = self.plan.read_text()
        self.cli('build')
        self.plan.write_text(original.replace('env: [', 'env: [{ name: "FLAVOR", value: "test" }, ', 1))
        log = subprocess.check_output(['bash', 'run.sh', '-v'], cwd=self.work, text=True, timeout=30)
        self.assertIn(f'executor pid {server.pid}: building generation 2', log)
        self.assertIn('cache hit //app:generate', log)
        self.assertIn('building //app:server/cargo', log)
        for invalid, reason in [(original.replace('[Build.artifact(message, ', '[Build.artifact({ producer: "//missing" }, "x", "x"), Build.artifact(message, '), 'UnknownDependency'),
                                (original + '\nbroken = 1 + "x"\n', 'ConfigureFailed')]:
            self.plan.write_text(invalid)
            self.assertIn(reason, self.cli('build', code=1))
            self.assertIn(f'executor pid {server.pid}: generation 2,', self.cli('status'))
        self.plan.write_text(original)
        self.assertEqual(self.cli('build').count('cache hit //app:'), 3)
        self.assertIn('undeclared input was unavailable', self.cli('build', 'probe', code=1))
        self.assertIn('cache hit //app:server', self.cli('build'))
        server.kill()
        server.wait(timeout=5)
        self.assertEqual(self.cli('build').count('cache hit //app:'), 3)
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
        self.assertFalse((self.shared / 'store').exists())
        self.assertEqual(list((self.shared / 'work').iterdir()), [])
        self.plan.write_text(original)
        self.cli('build', 'internal')
        entry, = (self.shared / 'store').iterdir()
        self.assertEqual([p.name for p in entry.iterdir()], ['message'])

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
            client.sendall(b'SXR0')
            self.assertIn(b'unsupported protocol version', client.makefile('rb').read())
        self.assertIn('generation 0,', self.cli('status'))


def run_all():
    """Runs every test, several at once. Each changes its process's environment, so
    it gets a process of its own."""
    names = unittest.defaultTestLoader.getTestCaseNames(Six)
    # The longest start first, or the end would wait for them.
    names.sort(key=lambda name: name not in ('test_self_build', 'test_cargo_zig_interop', 'test_zig', 'test_kept_trees'))

    def run(name):
        start = time.monotonic()
        result = subprocess.run([sys.executable, __file__, f'Six.{name}'], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        verdict = 'FAILED' if result.returncode else 'ok'
        print(f'{result.stdout if result.returncode else ""}{name} ... {verdict}, {time.monotonic() - start:.0f} s', flush=True)
        return result.returncode

    # Most tests start several processes themselves.
    with concurrent.futures.ThreadPoolExecutor(max(1, os.cpu_count() // 2)) as pool:
        failed = [name for name, code in zip(names, pool.map(run, names)) if code]
    print(f'{len(names) - len(failed)} of {len(names)} tests passed')
    return f'Failed: {", ".join(failed)}' if failed else 0


if __name__ == '__main__':
    if len(sys.argv) == 1:
        sys.exit(run_all())
    unittest.main(verbosity=2)
