"""Exercise the installed executor against isolated workspaces and empty stores."""

import base64
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import tarfile
import textwrap
import tempfile
import threading
import time
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parent
SIX = ROOT / '.out/six'
EMULATED = Path('/proc/sys/fs/binfmt_misc/qemu-aarch64').exists()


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
        for name in ('platform', 'demo', 'generator', 'packages'):
            shutil.copytree(ROOT / name, self.work / name, ignore=shutil.ignore_patterns('target'))
        shutil.copytree(ROOT / 'examples/cargo', self.work / 'examples/cargo', ignore=shutil.ignore_patterns('target'))
        shutil.copy(ROOT / 'six.json', self.work)
        for source in [*ROOT.glob('*.zig'), *ROOT.glob('*.lock'), *ROOT.glob('*.sh'), ROOT / 'plan.roc']:
            shutil.copy(source, self.work)
        self.plan = self.work / 'plan.roc'
        self.sock = self.out / 'executor.sock'
        # Packages outside this checkout link toolchains from a private user cache.
        roc = os.environ.get('ROC_CACHE_DIR') or Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache') / 'roc'
        self.cache = self.work / 'cache'
        (self.cache / 'six/.out').mkdir(parents=True)
        (self.cache / 'six/.out/toolchains').symlink_to(ROOT / '.out/toolchains')
        patch = mock.patch.dict(os.environ, XDG_CACHE_HOME=str(self.cache), ROC_CACHE_DIR=str(roc))
        patch.start()
        self.addCleanup(patch.stop)

    def cli(self, *args, code=0, env=None, cwd=None):
        result = subprocess.run([SIX, *args], cwd=cwd or self.work, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=180)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout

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

    def https(self, files):
        cert, key = self.out / 'cert.pem', self.out / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                        '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
                        '-keyout', key, '-out', cert], stderr=subprocess.PIPE, check=True)
        requests = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                if self.path not in files:
                    self.send_error(404)
                    return
                payload = files[self.path]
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

    def test_registry(self):
        files = {}
        server, env, base, requests = self.https(files)
        releases = []
        for name in ('hello', 'world'):
            directory = self.work / 'packages' / name
            manifest = json.loads((directory / 'six.json').read_text())
            data = (directory / 'message.c').read_bytes()
            files[f'/{name}.c'] = data
            manifest['downloads'] = [{'path': 'message.c', 'url': f'{base}/{name}.c',
                                      'sha256': hashlib.sha256(data).hexdigest()}]
            releases.append(manifest)
            shutil.rmtree(directory)
        releases.append(dict(releases[1], version='0.3.0', downloads=[{
            'path': 'message.c', 'url': base + '/unused.c', 'sha256': '1' * 64}]))
        files['/index.json'] = json.dumps(releases).encode()
        registry = {'url': base + '/index.json', 'sha256': hashlib.sha256(files['/index.json']).hexdigest()}
        workspace = self.work / 'six.json'
        spec = {'root': {'name': 'hello', 'version': '^1.0.0'}, 'registry': registry}
        workspace.write_text(json.dumps(spec))
        self.cli('lock', env=env)
        lock = json.loads((self.work / 'six.lock').read_text())
        self.assertEqual(lock['registry'], registry)
        self.assertEqual([p['id'] for p in lock['packages']], ['world@0.2.3', 'hello@1.2.0'])
        self.assertEqual(requests, ['/index.json', '/hello.c', '/world.c'])
        shutil.rmtree(self.out / 'sources')
        self.assertIn('OfflineCacheMiss', self.cli('package', '--frozen', env=env, code=1))
        self.assertEqual(len(requests), 3)
        self.assertIn('verified sources for 2 packages', self.cli('fetch', env=env))
        self.assertEqual(requests[3:], requests[:3])
        server.shutdown()
        shutil.rmtree(self.out / 'store')
        self.serve()
        log = self.cli('package', '--frozen')
        result = self.work / log.split('artifact hello@1.2.0/result: ')[1].splitlines()[0]
        self.assertEqual(result.read_text().strip().splitlines(), ['"Hello, "', '"world!"'])
        self.assertEqual(self.cli('package', '--frozen').count('cache hit '), 3)
        registry['sha256'] = '0' * 64
        workspace.write_text(json.dumps(spec))
        self.assertIn('StaleLock', self.cli('fetch', code=1))

    def test_registry_boundaries(self):
        files = {}
        _, env, base, requests = self.https(files)
        manifest = json.loads((self.work / 'packages/world/six.json').read_text())
        for fields, reason in [
                ({}, 'UnpinnedRegistrySource'),
                ({'name': 'config'}, 'PackageSourceConflict'),
                ({'dependencies': [{'name': 'config', 'version': '1.0.0'}]}, 'RegistryRequiresLocalPackage'),
                ({'build': dict(manifest['build'], toolchain='private.txt')}, 'UnknownRegistryToolchain'),
                ({'downloads': [{'path': 'message.c', 'url': base + '1/data', 'sha256': 'a' * 64}]},
                 'ForeignRegistrySource')]:
            files['/index.json'] = json.dumps([dict(manifest, **fields)]).encode()
            spec = {'members': ['packages/config'], 'root': {'name': 'world', 'version': '0.2.3'},
                    'registry': {'url': base + '/index.json',
                                 'sha256': hashlib.sha256(files['/index.json']).hexdigest()}}
            (self.work / 'six.json').write_text(json.dumps(spec))
            self.assertIn(reason, self.cli('lock', env=env, code=1))
        self.assertEqual(requests, ['/index.json'] * 5)

    def test_trees_and_archives(self):
        def archive(entries):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode='w:gz') as tar:
                for name, body, mode in entries:
                    info = tarfile.TarInfo(name)
                    if body is None:
                        info.type, info.linkname = tarfile.SYMTYPE, 'main.c'
                    else:
                        info.size, info.mode = len(body), mode
                    tar.addfile(info, io.BytesIO(body or b''))
            return data.getvalue()

        tool = textwrap.dedent("""\
            #include <stdio.h>
            #include <sys/stat.h>
            #include "shout.h"
            int main(void) {
              mkdir("/tmp/out/result", 0755);
              mkdir("/tmp/out/result/upper", 0755);
              FILE *in = fopen("data/nested/b.txt", "r"), *out = fopen("/tmp/out/result/upper/b.txt", "w");
              if (!in || !out) return 1;
              shout(in, out);
              return 0;
            }
            """).encode()
        shout = b'#include <ctype.h>\nstatic void shout(FILE *i, FILE *o) { for (int c; (c = fgetc(i)) != EOF;) fputc(toupper(c), o); }\n'
        files = {'/kit.tgz': archive([('kit-1.0/src/main.c', tool, 0o644), ('kit-1.0/src/include/shout.h', shout, 0o644)])}
        _, env, base, _ = self.https(files)
        project = self.work / 'trees'
        (project / 'tool').mkdir(parents=True)
        (project / 'app/data/nested').mkdir(parents=True)
        shutil.copy(ROOT / 'bootstrap.lock', project)
        (project / 'six.json').write_text(json.dumps({'root': {'name': 'app', 'version': '1.0.0'}, 'members': ['tool', 'app']}))
        zig_env = [{'name': 'HOME', 'value': '/tmp'}, {'name': 'ZIG_LIB_DIR', 'value': '/lib'}]
        download = {'path': 'kit', 'url': base + '/kit.tgz', 'sha256': hashlib.sha256(files['/kit.tgz']).hexdigest(),
                    'unpack': 'tar.gz', 'strip': 1}
        manifest = {'name': 'tool', 'version': '1.0.0', 'downloads': [download], 'build': {
            'toolchain': 'bootstrap.lock', 'env': zig_env, 'sources': ['kit'],
            'argv': ['/zig', 'cc', '-target', 'x86_64-linux-musl', '-Ikit/src/include', 'kit/src/main.c', '-o', '/tmp/out/result']}}
        (project / 'tool/six.json').write_text(json.dumps(manifest))
        app = {'name': 'app', 'version': '1.0.0', 'dependencies': [{'name': 'tool', 'version': '1.0.0'}],
               'build': {'toolchain': 'bootstrap.lock', 'argv': ['/tmp/work/deps/tool'], 'sources': ['data']}}
        (project / 'app/six.json').write_text(json.dumps(app))
        (project / 'app/data/a.txt').write_text('alpha\n')
        (project / 'app/data/nested/b.txt').write_text('bravo\n')

        self.assertIn('unpacked kit: ', self.cli('lock', cwd=project, env=env))
        self.assertEqual(json.loads((project / 'six.lock').read_text())['packages'][0]['downloads'], [download])
        log = self.cli('package', '--frozen', cwd=project)
        built = lambda name: project / log.split(f'artifact {name}@1.0.0/result: ')[1].splitlines()[0]
        self.assertTrue(os.access(built('tool'), os.X_OK))
        result = built('app')
        self.assertEqual(sorted(str(p.relative_to(result)) for p in result.rglob('*')), ['upper', 'upper/b.txt'])
        self.assertEqual((result / 'upper/b.txt').read_text(), 'BRAVO\n')

        # Nested edits and modes rebuild the consumer alone.
        (project / 'app/data/nested/b.txt').write_text('charlie\n')
        log = self.cli('package', '--frozen', cwd=project)
        self.assertIn('cache hit tool@1.0.0', log)
        self.assertEqual((built('app') / 'upper/b.txt').read_text(), 'CHARLIE\n')
        (project / 'app/data/a.txt').chmod(0o755)
        self.assertIn('building app@1.0.0', self.cli('package', '--frozen', cwd=project))
        self.assertEqual(self.cli('package', '--frozen', cwd=project).count('cache hit '), 2)

        app['build']['sources'] = ['data', 'data/a.txt']
        (project / 'app/six.json').write_text(json.dumps(app))
        self.assertIn('OverlappingInputPath', self.cli('package', '--frozen', cwd=project, code=1))

        download['strip'] = 0
        (project / 'tool/six.json').write_text(json.dumps(manifest))
        self.assertIn('StaleLock', self.cli('package', '--locked', cwd=project, code=1))
        for entries, error in [([('kit-1.0/../evil.c', tool, 0o644)], 'InvalidPath'),
                               ([('kit-1.0/src/main.c', tool, 0o644), ('kit-1.0/link.c', None, 0)], 'UnsupportedArchiveEntry')]:
            files['/bad.tgz'] = archive(entries)
            download.update(url=base + '/bad.tgz', sha256=hashlib.sha256(files['/bad.tgz']).hexdigest(), strip=1)
            (project / 'tool/six.json').write_text(json.dumps(manifest))
            self.assertIn(error, self.cli('package', cwd=project, env=env, code=1))
            self.assertFalse((project / f'.out/sources/{download["sha256"]}-1').exists())

    def test_root_package_with_integrity(self):
        data = b'const char *message = "pinned by integrity";\n'
        files = {'/message.h': data}
        _, env, base, requests = self.https(files)
        project = self.work / 'single'
        (project / 'src/deep').mkdir(parents=True)
        subprocess.run(['git', 'init', '-q', project], check=True)
        shutil.copy(ROOT / 'bootstrap.lock', project)
        (project / 'src/main.c').write_text('#include <stdio.h>\n#include "message.h"\nint main(void) { puts(message); }\n')
        sri = 'sha512-' + base64.b64encode(hashlib.sha512(data).digest()).decode()
        manifest = {'name': 'single', 'version': '1.0.0',
                    'downloads': [{'path': 'include/message.h', 'url': base + '/message.h', 'integrity': sri}],
                    'build': {'toolchain': 'bootstrap.lock', 'sources': ['src', 'include'],
                              'env': [{'name': 'HOME', 'value': '/tmp'}, {'name': 'ZIG_LIB_DIR', 'value': '/lib'}],
                              'argv': ['/zig', 'cc', '-target', 'x86_64-linux-musl', '-Iinclude', 'src/main.c', '-o', '/tmp/out/result']}}
        (project / 'six.json').write_text(json.dumps(manifest))
        self.cli('lock', cwd=project / 'src/deep', env=env)
        lock = json.loads((project / 'six.lock').read_text())
        self.assertEqual([(p['id'], p['path'], p['downloads'][0]['integrity']) for p in lock['packages']], [('single@1.0.0', '.', sri)])
        log = self.cli('package', '--frozen', cwd=project / 'src')
        binary = project / log.split('artifact single@1.0.0/result: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary]), b'pinned by integrity\n')
        self.assertEqual(requests, ['/message.h'])

        files['/message.h'] = data.replace(b'pinned', b'swapped')
        shutil.rmtree(project / '.out/sources')
        self.assertIn('SourceChecksumMismatch', self.cli('package', cwd=project, env=env, code=1))
        for bad in [sri[:-4] + '====', 'sha384-' + sri[7:], sri.replace('sha512-', 'sha512-!')]:
            manifest['downloads'][0]['integrity'] = bad
            (project / 'six.json').write_text(json.dumps(manifest))
            self.assertIn('InvalidChecksum', self.cli('package', cwd=project, env=env, code=1))

    def test_pnpm_import(self):
        def tarball(files):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode='w:gz') as tar:
                for name, body in files.items():
                    info = tarfile.TarInfo('package/' + name)
                    info.size = len(body)
                    tar.addfile(info, io.BytesIO(body))
            return data.getvalue()

        files = {}
        _, env, base, _ = self.https(files)
        releases = {'a@1.0.0': 'a', '@s/b@2.0.0': 'b', 'c-musl@1.0.0': 'musl', 'c-glibc@1.0.0': 'glibc', 'win@1.0.0': 'win'}
        meta = {'c-musl@1.0.0': "\n    libc: [musl]", 'c-glibc@1.0.0': "\n    libc: [glibc]", 'win@1.0.0': "\n    os: [win32]\n    cpu: ['!arm']",
                'a@1.0.0': "\n    hasBin: true", '@s/b@2.0.0': "\n    hasBin: true"}
        # Executables: a map with names that must not escape, and a bare string.
        bins = {'a@1.0.0': {'package.json': json.dumps({'name': 'a', 'bin': {'a-cli': 'bin/cli.js', '../up': 'bin/cli.js', 'out': '../../../x'}}).encode(),
                            'bin/cli.js': b'#!/usr/bin/env node\nconsole.log(1)\n'},
                '@s/b@2.0.0': {'package.json': json.dumps({'name': '@s/b', 'bin': './b.js'}).encode(), 'b.js': b'console.log(2)\n'}}
        packages = []
        for release, text in releases.items():
            url = f'/{release.replace("/", "+")}.tgz'
            files[url] = tarball({'index.txt': text.encode(), './extra/./note.txt': b'dot components\n', **bins.get(release, {})})
            sri = 'sha512-' + base64.b64encode(hashlib.sha512(files[url]).digest()).decode()
            packages.append(f"  '{release}':\n    resolution: {{integrity: {sri}, tarball: {base}{url}}}{meta.get(release, '')}\n")
        lock = textwrap.dedent("""\
            lockfileVersion: '9.0'

            settings:
              autoInstallPeers: true

            importers:

              .:
                dependencies:
                  a:
                    specifier: ^1.0.0
                    version: 1.0.0(@s/b@2.0.0)
                  bee:
                    specifier: npm:@s/b@^2
                    version: '@s/b@2.0.0'
                optionalDependencies:
                  win:
                    specifier: ^1.0.0
                    version: 1.0.0

              packages/web:
                dependencies:
                  a:
                    specifier: ^1.0.0
                    version: 1.0.0(@s/b@2.0.0)
                  lib:
                    specifier: workspace:*
                    version: link:../lib

            packages:

            """) + '\n'.join(packages) + textwrap.dedent("""
            snapshots:

              a@1.0.0(@s/b@2.0.0):
                dependencies:
                  '@s/b': 2.0.0
                optionalDependencies:
                  c-glibc: 1.0.0
                  c-musl: 1.0.0
                transitivePeerDependencies:
                  - supports-color

              '@s/b@2.0.0': {}

              c-glibc@1.0.0: {}

              c-musl@1.0.0: {}

              win@1.0.0: {}
            """)
        project = self.work / 'pnpm'
        (project / 'packages/web/node_modules').mkdir(parents=True)
        (project / 'packages/lib').mkdir()
        (project / 'packages/lib/index.txt').write_text('lib')
        (project / 'packages/lib/package.json').write_text(json.dumps({'name': 'lib', 'bin': {'lib-tool': 'index.txt'}}))
        (project / 'packages/web/dist').mkdir()
        (project / 'packages/web/dist/stale.txt').write_text('local build')
        # A local install's symlinks are ignored, not read.
        (project / 'packages/web/node_modules/stale').symlink_to('/etc')
        subprocess.run(['git', 'init', '-q', project], check=True)
        (project / 'pnpm-lock.yaml').write_text(lock)
        (project / 'coverage').mkdir()
        (project / '.gitignore').write_text('/coverage/\n')
        (project / 'package.json').write_text(json.dumps({'name': '@me/App', 'version': '1.2.3', 'scripts': {'build': 'tsdown', 'lint': 'eslint .'}}))
        self.assertIn('six.json now reads pnpm-lock.yaml: 3 npm packages and 8 links', self.cli('import', 'pnpm', cwd=project))
        manifest = json.loads((project / 'six.json').read_text())
        self.assertEqual((manifest['name'], manifest['version'], manifest['build']['toolchain'], manifest['pnpm']),
                         ('me-app', '1.2.3', 'node.lock', 'pnpm-lock.yaml'))
        sources = ['.gitignore', 'node_modules', 'package.json', 'packages', 'pnpm-lock.yaml']
        # Scripts run through busybox sh with the dependencies' executables on PATH.
        env_vars = [{'name': 'HOME', 'value': '/tmp'}, {'name': 'PATH', 'value': '/tmp/work/node_modules/.bin:/usr/local/bin:/usr/bin:/bin'},
                    {'name': 'pnpm_config_verify_deps_before_run', 'value': 'false'}]
        self.assertEqual(manifest['build'], {'toolchain': 'node.lock', 'argv': ['/bin/sh', '-c', 'tsdown'], 'sources': sources, 'env': env_vars, 'output': 'dist'})
        self.assertEqual(manifest['tasks'], {'lint': {'toolchain': 'node.lock', 'argv': ['/bin/sh', '-c', 'eslint .'], 'sources': sources, 'env': env_vars, 'stdout': True}})
        self.assertEqual((manifest['downloads'], manifest['links']), ([], []))
        self.assertEqual((project / 'node.lock').read_bytes(), (ROOT / 'node.lock').read_bytes())
        self.assertEqual((project / '.gitignore').read_text(), '/coverage/\n.out/\n')

        # Resolve the way Node does: a package's dependencies sit beside its real path.
        (project / 'check.c').write_text(textwrap.dedent("""\
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            static void cat(FILE *out, const char *path, size_t hide) {
              char line[64] = "missing";
              FILE *f = fopen(path, "r");
              if (f) {
                if (!fgets(line, sizeof line, f)) line[0] = 0;
                line[strcspn(line, "\\n")] = 0;
                fclose(f);
              }
              fprintf(out, "%s: %s\\n", path + hide, line);
            }
            #include <sys/stat.h>
            /* A .bin shim: its mode inside the sandbox and the line that runs the target. */
            static void shim(FILE *out, const char *path) {
              char line[256] = "missing";
              struct stat st;
              FILE *f = fopen(path, "r");
              if (f) {
                if (!fgets(line, sizeof line, f) || !fgets(line, sizeof line, f)) line[0] = 0;
                line[strcspn(line, "\\n")] = 0;
                fclose(f);
              }
              fprintf(out, "%s: %o %s\\n", path, stat(path, &st) ? 0 : st.st_mode & 0777, line);
            }
            int main(int argc, char **argv) {
              FILE *out = fopen(argc > 1 ? argv[1] : "/tmp/out/result", "w");
              char real[4096], path[4200];
              cat(out, "node_modules/a/index.txt", 0);
              cat(out, "node_modules/bee/index.txt", 0);
              if (!realpath("node_modules/a", real)) return 1;
              for (const char **dep = (const char *[]){"@s/b", "c-musl", "c-glibc", 0}; *dep; dep++) {
                snprintf(path, sizeof path, "%s/../%s/index.txt", real, *dep);
                cat(out, path, sizeof "/tmp/work/node_modules/.pnpm" - 1);
              }
              cat(out, "node_modules/win/index.txt", 0);
              cat(out, "node_modules/a/extra/note.txt", 0);
              cat(out, "packages/web/node_modules/a/index.txt", 0);
              cat(out, "packages/web/node_modules/lib/index.txt", 0);
              cat(out, "packages/web/node_modules/stale/hostname", 0);
              for (const char **dep = (const char *[]){"@s/b", "a", "bee", "c-glibc", "c-musl", "lib", "win", 0}; *dep; dep++) {
                snprintf(path, sizeof path, "node_modules/.pnpm/node_modules/%s/index.txt", *dep);
                cat(out, path, 0);
              }
              shim(out, "node_modules/.bin/a-cli");
              shim(out, "node_modules/.bin/b");
              shim(out, "packages/web/node_modules/.bin/a-cli");
              shim(out, "packages/web/node_modules/.bin/lib-tool");
              shim(out, "node_modules/.bin/out");
              cat(out, "packages/web/dist/stale.txt", 0);
              FILE *beside = fopen("packages/web/written.txt", "w");
              fprintf(out, "writable copy: %s\\n", beside && fputs("x", beside) >= 0 ? "yes" : "no");
              return 0;
            }
            """))
        shutil.copy(ROOT / 'bootstrap.lock', project)
        manifest['build'] = {'toolchain': 'bootstrap.lock', 'sources': ['check.c', 'packages', 'node_modules'],
                             'env': [{'name': 'HOME', 'value': '/tmp'}, {'name': 'ZIG_LIB_DIR', 'value': '/lib'}],
                             'argv': ['/zig', 'run', '-target', 'x86_64-linux-musl', '-lc', 'check.c']}
        (project / 'six.json').write_text(json.dumps(manifest))
        self.cli('lock', cwd=project, env=env)
        pnpm = 'node_modules/.pnpm/'
        self.assertEqual([d['path'] for d in json.loads((project / 'six.lock').read_text())['packages'][0]['downloads']], [
            pnpm + '@s+b@2.0.0/node_modules/@s/b', pnpm + 'a@1.0.0_@s+b@2.0.0/node_modules/a', pnpm + 'c-musl@1.0.0/node_modules/c-musl'])
        log = self.cli('package', '--frozen', cwd=project)
        result = project / log.split('artifact me-app@1.2.3/result: ')[1].splitlines()[0]
        self.assertEqual(result.read_text().splitlines(), [
            'node_modules/a/index.txt: a', 'node_modules/bee/index.txt: b',
            '/a@1.0.0_@s+b@2.0.0/node_modules/a/../@s/b/index.txt: b',
            '/a@1.0.0_@s+b@2.0.0/node_modules/a/../c-musl/index.txt: musl',
            '/a@1.0.0_@s+b@2.0.0/node_modules/a/../c-glibc/index.txt: missing',
            'node_modules/win/index.txt: missing', 'node_modules/a/extra/note.txt: dot components',
            'packages/web/node_modules/a/index.txt: a', 'packages/web/node_modules/lib/index.txt: lib',
            'packages/web/node_modules/stale/hostname: missing',
            # Packages other than the root's direct dependencies are hoisted
            # by their own names.
            'node_modules/.pnpm/node_modules/@s/b/index.txt: b', 'node_modules/.pnpm/node_modules/a/index.txt: missing',
            'node_modules/.pnpm/node_modules/bee/index.txt: missing', 'node_modules/.pnpm/node_modules/c-glibc/index.txt: missing',
            'node_modules/.pnpm/node_modules/c-musl/index.txt: musl', 'node_modules/.pnpm/node_modules/lib/index.txt: missing',
            'node_modules/.pnpm/node_modules/win/index.txt: missing',
            # The 0644 targets run through their #! interpreter, or node for bare JavaScript.
            'node_modules/.bin/a-cli: 755 exec node "$(dirname "$0")/../.pnpm/a@1.0.0_@s+b@2.0.0/node_modules/a/bin/cli.js" "$@"',
            'node_modules/.bin/b: 755 exec node "$(dirname "$0")/../.pnpm/@s+b@2.0.0/node_modules/@s/b/b.js" "$@"',
            'packages/web/node_modules/.bin/a-cli: 755 exec node "$(dirname "$0")/../../../../node_modules/.pnpm/a@1.0.0_@s+b@2.0.0/node_modules/a/bin/cli.js" "$@"',
            'packages/web/node_modules/.bin/lib-tool: 755 exec "$(dirname "$0")/../../../lib/index.txt" "$@"',
            'node_modules/.bin/out: 0 missing',
            'packages/web/dist/stale.txt: local build', 'writable copy: yes'])

        # An output directory replaces the copied source there and stays out of the checkout.
        manifest['build']['output'] = 'packages/web/dist'
        manifest['build']['argv'] = manifest['build']['argv'] + ['--', 'packages/web/dist/report.txt']
        (project / 'six.json').write_text(json.dumps(manifest))
        log = self.cli('package', '--frozen', cwd=project)
        built = project / log.split('artifact me-app@1.2.3/result: ')[1].splitlines()[0]
        self.assertEqual(os.listdir(built), ['report.txt'])
        self.assertIn('packages/web/dist/stale.txt: missing', (built / 'report.txt').read_text())
        self.assertEqual(os.listdir(project / 'packages/web/dist'), ['stale.txt'])
        del manifest['build']['output']
        manifest['build']['argv'] = manifest['build']['argv'][:-2]
        (project / 'six.json').write_text(json.dumps(manifest))
        self.assertFalse((project / 'packages/web/written.txt').exists())

        # The lockfile stays the source of truth: changing it stales six.lock.
        self.cli('import', 'pnpm', cwd=project)
        self.assertEqual(json.loads((project / 'six.json').read_text()), manifest)
        (project / 'pnpm-lock.yaml').write_text(lock.replace("      c-musl: 1.0.0\n", ""))
        self.assertIn('StaleLock', self.cli('package', '--locked', cwd=project, code=1))
        (project / 'pnpm-lock.yaml').write_text(lock.replace("  '@s/b@2.0.0': {}", "  '@s/b@2.0.0':\n    dependencies:\n      x: link:../x"))
        self.assertIn('UnsupportedPnpmDependency', self.cli('import', 'pnpm', cwd=project, code=1))
        (project / 'pnpm-lock.yaml').write_text(lock.replace("lockfileVersion: '9.0'", "lockfileVersion: '6.0'"))
        self.assertIn('UnsupportedPnpmLockVersion', self.cli('import', 'pnpm', cwd=project, code=1))

    def test_pnpm_glibc(self):
        # A native package built for each CPU and C library, as napi-rs and DuckDB publish them.
        files = {}
        _, env, base, _ = self.https(files)
        packages, lines = {'n@1.0.0': ''}, []
        for libc in ['musl', 'glibc']:
            packages[f'n-{libc}@1.0.0'] = f"\n    os: [linux]\n    cpu: [x64]\n    libc: [{libc}]"
            packages[f'n-arm64-{libc}@1.0.0'] = f"\n    os: [linux]\n    cpu: [arm64]\n    libc: [{libc}]"
        for release, meta in packages.items():
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode='w:gz') as tar:
                body = json.dumps({'name': release.split('@')[0], 'version': '1.0.0'}).encode()
                info = tarfile.TarInfo('package/package.json')
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
            files[f'/{release}.tgz'] = data.getvalue()
            sri = 'sha512-' + base64.b64encode(hashlib.sha512(data.getvalue()).digest()).decode()
            lines.append(f"  '{release}':\n    resolution: {{integrity: {sri}, tarball: {base}/{release}.tgz}}{meta}\n")
        lock = textwrap.dedent("""\
            lockfileVersion: '9.0'

            importers:

              .:
                dependencies:
                  n:
                    specifier: 1.0.0
                    version: 1.0.0

            packages:

            """) + '\n'.join(lines) + textwrap.dedent("""
            snapshots:

              n@1.0.0:
                optionalDependencies:
                  n-arm64-glibc: 1.0.0
                  n-arm64-musl: 1.0.0
                  n-glibc: 1.0.0
                  n-musl: 1.0.0

              n-arm64-glibc@1.0.0:
                optional: true

              n-arm64-musl@1.0.0:
                optional: true

              n-glibc@1.0.0:
                optional: true

              n-musl@1.0.0:
                optional: true
            """)
        project = self.work / 'glibc'
        project.mkdir()
        (project / 'pnpm-lock.yaml').write_text(lock)
        (project / 'package.json').write_text(json.dumps({'name': 'glibc', 'version': '1.0.0', 'scripts': {'build':
            'mkdir -p dist && { ls node_modules/.pnpm; node -p "process.report.getReport().header.glibcVersionRuntime"; } > dist/out.txt'}}))
        subprocess.run(['git', 'init', '-q', project], check=True)

        def result(log):
            found = re.search(r'^(?:artifact|cache hit) glibc@1.0.0(?:/result)?: (\S+?)(?:/result)?$', log, re.M)
            return found[1], (project / found[1] / 'result/out.txt').read_text()

        # ARM64 hosts run the same six.lock under qemu-user when it is registered.
        emulated = EMULATED
        arm = self.arm64() if emulated else None

        def build(*flags):
            for name in ['node.lock', 'node-aarch64.lock']:
                (project / name).unlink(missing_ok=True)
            self.cli('import', 'pnpm', *flags, cwd=project)
            self.cli('lock', cwd=project, env=env)
            entry = json.loads((project / 'six.lock').read_text())['packages'][0]
            self.assertEqual([[d['path'].split('/')[2] for d in entry[key]] for key in ['downloads', 'aarch64']],
                             [[f'n-{flags and "glibc" or "musl"}@1.0.0', 'n@1.0.0'], [f'n-arm64-{flags and "glibc" or "musl"}@1.0.0', 'n@1.0.0']])
            x64 = result(self.cli('package', '--locked', cwd=project, env=env))
            if not emulated:
                return x64, None
            run = subprocess.run([arm, 'package', '--locked'], cwd=project, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
            self.assertEqual(run.returncode, 0, run.stdout)
            return x64, result(run.stdout)
        # The glibc toolchain runs the official Node build on its own pinned
        # glibc and lays out the glibc package instead of the musl one.
        glibc, arm_glibc = build('--glibc')
        for name, embedded in [('node.lock', 'node-glibc.lock'), ('node-aarch64.lock', 'node-glibc-aarch64.lock')]:
            self.assertEqual((project / name).read_bytes(), (ROOT / embedded).read_bytes())
        self.assertEqual(glibc[1], 'n-glibc@1.0.0\nn@1.0.0\nnode_modules\n2.44\n')
        musl, arm_musl = build()
        for name in ['node.lock', 'node-aarch64.lock']:
            self.assertEqual((project / name).read_bytes(), (ROOT / name).read_bytes())
        self.assertEqual(musl[1], 'n-musl@1.0.0\nn@1.0.0\nnode_modules\nundefined\n')
        self.assertNotEqual(glibc[0], musl[0])
        if emulated:
            self.assertEqual(arm_glibc[1], 'n-arm64-glibc@1.0.0\nn@1.0.0\nnode_modules\n2.36\n')
            self.assertEqual(arm_musl[1], 'n-arm64-musl@1.0.0\nn@1.0.0\nnode_modules\nundefined\n')
            self.assertEqual(len({glibc[0], musl[0], arm_glibc[0], arm_musl[0]}), 4)
        # An existing node.lock decides the C library.
        self.assertIn('node.lock pins Node\'s musl build; remove it to import with --glibc', self.cli('import', 'pnpm', '--glibc', cwd=project, code=1))

    def test_pnpm_patches(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, body in {'index.txt': b'one\ntwo\nthree\n', 'gone.txt': b'old\n'}.items():
                info = tarfile.TarInfo('package/' + name)
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
        files = {'/p.tgz': data.getvalue()}
        _, env, base, _ = self.https(files)
        sri = 'sha512-' + base64.b64encode(hashlib.sha512(files['/p.tgz']).digest()).decode()
        diff = textwrap.dedent("""\
            diff --git a/index.txt b/index.txt
            --- a/index.txt
            +++ b/index.txt
            @@ -1,3 +1,3 @@
             one
            -two
            +patched
             three
            diff --git a/gone.txt b/gone.txt
            deleted file mode 100644
            --- a/gone.txt
            +++ /dev/null
            @@ -1 +0,0 @@
            -old
            diff --git a/run.sh b/run.sh
            new file mode 100755
            --- /dev/null
            +++ b/run.sh
            @@ -0,0 +1,2 @@
            +#!/bin/sh
            +echo added
            """)
        project = self.work / 'patched'
        (project / 'patches').mkdir(parents=True)
        subprocess.run(['git', 'init', '-q', project], check=True)
        (project / 'package.json').write_text(json.dumps({'name': 'pp', 'version': '1.0.0'}))

        def pin(text, entry):
            (project / 'patches/p@1.0.0.patch').write_text(text)
            h = hashlib.sha256(text.encode()).hexdigest()
            (project / 'pnpm-lock.yaml').write_text(textwrap.dedent("""\
                lockfileVersion: '9.0'

                patchedDependencies:
                  p@1.0.0:ENTRY

                importers:

                  .:
                    dependencies:
                      p:
                        specifier: 1.0.0
                        version: 1.0.0(patch_hash=HASH)

                packages:

                  p@1.0.0:
                    resolution: {integrity: SRI, tarball: BASE/p.tgz}

                snapshots:

                  p@1.0.0(patch_hash=HASH): {}
                """).replace('ENTRY', entry.format(h=h)).replace('HASH', h).replace('SRI', sri).replace('BASE', base))

        def build():
            log = self.cli('package', '--locked', cwd=project, env=env)
            found = re.search(r'^(?:artifact pp@1.0.0/result|cache hit pp@1.0.0): (\S+?)(?:/result)?$', log, re.M)
            return log, (project / found[1] / 'result').read_text()

        # pnpm 9 records the patch path in the lockfile.
        pin(diff, "\n    hash: {h}\n    path: patches/p@1.0.0.patch")
        self.cli('import', 'pnpm', cwd=project)
        manifest = json.loads((project / 'six.json').read_text())
        manifest['build']['argv'] = ['/bin/sh', '-c', 'cd node_modules/p && { cat index.txt; ls; ./run.sh; } > /tmp/out/result']
        (project / 'six.json').write_text(json.dumps(manifest))
        self.cli('lock', cwd=project, env=env)
        log, result = build()
        self.assertEqual(result, 'one\npatched\nthree\nindex.txt\nrun.sh\nadded\n')

        # Later pnpm keeps the path in pnpm-workspace.yaml.
        pin(diff, " {h}")
        (project / 'pnpm-workspace.yaml').write_text('patchedDependencies:\n  p@1.0.0: patches/p@1.0.0.patch\n')
        self.cli('lock', cwd=project, env=env)
        self.assertEqual(build()[1], result)

        # A patch edited after pnpm install no longer matches the lockfile.
        (project / 'patches/p@1.0.0.patch').write_text(diff.replace('+patched', '+tampered'))
        self.assertIn('PatchChecksumMismatch', self.cli('package', '--locked', cwd=project, env=env, code=1))

        # A pinned patch whose context is missing from the package fails the fetch.
        pin(diff.replace(' three', ' four'), " {h}")
        failed = self.cli('lock', cwd=project, env=env, code=1)
        self.assertIn('patch patches/p@1.0.0.patch does not apply to node_modules/.pnpm/p@1.0.0_patch_hash=', failed)
        self.assertIn('PatchDoesNotApply', failed)

    def test_pnpm_local_dependencies(self):
        project = self.work / 'local'
        files = {
            'packages/app/package.json': {'name': 'app', 'version': '1.0.0', 'scripts': {'build':
                'mkdir -p dist && d=$(realpath node_modules/dir-a) && { cat $d/lib/a.txt $d/../link-b/b.txt; cd $d; find . -mindepth 1 | sort; readlink lib/alias.txt;'
                ' ls -A /tmp/work/packages/app/node_modules/.bin /tmp/work/node_modules/.pnpm/node_modules; } > /tmp/work/packages/app/dist/out.txt'}},
            'packages/other/package.json': {'name': 'other', 'version': '1.0.0', 'scripts': {'build': 'mkdir -p dist && cat node_modules/tgz-c/c.txt > dist/out.txt'}},
            'vendor/dir-a/package.json': {'name': 'dir-a', 'version': '1.0.0', 'files': ['lib', '!lib/drop.txt'], 'bin': {'@x/a': 'lib/a.js'},
                                          'bundleDependencies': ['link-b']},
            'vendor/link-b/package.json': {'name': 'link-b', 'version': '1.0.0', 'bin': {'b': 'b.sh'}},
            'package.json': {'name': 'local', 'version': '1.0.0'},
        }
        for path, info in files.items():
            (project / path).parent.mkdir(parents=True, exist_ok=True)
            (project / path).write_text(json.dumps(info))
        (project / 'vendor/dir-a/lib').mkdir()
        (project / 'vendor/dir-a/lib/a.txt').write_text('a1\n')
        (project / 'vendor/dir-a/notes.txt').write_text('not packed\n')
        (project / 'vendor/link-b/b.txt').write_text('b1\n')
        (project / 'vendor/link-b/b.sh').write_text('#!/bin/sh\n')
        # npm-packlist 10's rules: negated `files`, nested ignore files, `**`,
        # extended globs, and symlinks that stay inside the package. Nothing
        # is installed to bundle.
        (project / 'vendor/dir-a/lib/a.js').write_text('#!/bin/sh\n')
        (project / 'vendor/dir-a/lib/drop.txt').write_text('')
        (project / 'vendor/dir-a/lib/.npmignore').write_text('**/*.@(tmp|bak)\n')
        (project / 'vendor/dir-a/lib/deep').mkdir()
        for name in ['lib/x.tmp', 'lib/y.bak', 'lib/deep/k.tmp', 'lib/deep/k.txt']:
            (project / 'vendor/dir-a' / name).write_text('')
        (project / 'vendor/dir-a/lib/alias.txt').symlink_to('a.txt')
        # Links out of the workspace and a nested install never reach the copy.
        (project / 'vendor/dir-a/evil').symlink_to('/etc')
        (project / 'vendor/dir-a/lib/host').symlink_to('/etc/hostname')
        (project / 'vendor/dir-a/node_modules/x').mkdir(parents=True)
        (project / 'vendor/dir-a/node_modules/x/y').write_text('')
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, body in {'package.json': b'{"name":"tgz-c","version":"1.0.0"}', 'c.txt': b'c1\n'}.items():
                info = tarfile.TarInfo('package/' + name)
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
        (project / 'vendor/c.tgz').write_bytes(data.getvalue())
        sri = 'sha512-' + base64.b64encode(hashlib.sha512(data.getvalue()).digest()).decode()
        # pnpm writes `file:` and nested `link:` paths relative to the lockfile.
        lock = textwrap.dedent("""\
            lockfileVersion: '9.0'

            importers:

              .: {}

              packages/app:
                dependencies:
                  dir-a:
                    specifier: file:../../vendor/dir-a
                    version: file:vendor/dir-a

              packages/other:
                dependencies:
                  tgz-c:
                    specifier: file:../../vendor/c.tgz
                    version: file:vendor/c.tgz

            packages:

              dir-a@file:vendor/dir-a:
                resolution: {directory: vendor/dir-a, type: directory}

              tgz-c@file:vendor/c.tgz:
                resolution: {integrity: SRI, tarball: file:vendor/c.tgz}
                version: 1.0.0

            snapshots:

              dir-a@file:vendor/dir-a:
                dependencies:
                  link-b: link:vendor/link-b

              tgz-c@file:vendor/c.tgz: {}
            """).replace('SRI', sri)
        (project / 'pnpm-lock.yaml').write_text(lock)
        (project / 'pnpm-workspace.yaml').write_text('packages:\n  - packages/*\n')
        subprocess.run(['git', 'init', '-q', project], check=True)
        (project / '.gitignore').write_text('dist/\n')
        self.cli('import', 'pnpm', cwd=project)
        manifest = json.loads((project / 'six.json').read_text())
        manifest['build']['argv'] = ['/bin/sh', '-c', 'cat packages/app/dist/out.txt packages/other/dist/out.txt > /tmp/out/result']
        manifest['build']['sources'] = [s for s in manifest['build']['sources'] if s != 'vendor']
        (project / 'six.json').write_text(json.dumps(manifest))
        self.assertIn('locked 3 packages', self.cli('lock', cwd=project))

        def build():
            log = self.cli('package', '--locked', cwd=project)
            found = re.search(r'^(?:artifact local@1.0.0/result|cache hit local@1.0.0): (\S+?)(?:/result)?$', log, re.M)
            return sorted(re.findall(r'^building (\w+)@', log, re.M)), (project / found[1] / 'result').read_text()
        # The copy holds what pnpm 12 packs, without node_modules or links
        # that leave it. As with pnpm, the store entry's `.bin` holds its own
        # executable, by its unscoped name, but not those of `link:`
        # dependencies, and every package but link-b is hoisted.
        self.assertEqual(build(), (['app', 'local', 'other'], 'a1\nb1\n./lib\n./lib/a.js\n./lib/a.txt\n./lib/alias.txt\n./lib/deep\n./lib/deep/k.txt\n'
                                   './node_modules\n./node_modules/.bin\n./node_modules/.bin/a\n./package.json\na.txt\n'
                                   '/tmp/work/node_modules/.pnpm/node_modules:\n.bin\napp\ndir-a\nother\ntgz-c\n\n/tmp/work/packages/app/node_modules/.bin:\na\nc1\n'))
        # Each member rebuilds for the local files it reaches and no others.
        (project / 'vendor/dir-a/notes.txt').write_text('still not packed\n')
        self.assertEqual(build()[0], [])
        (project / 'vendor/link-b/b.txt').write_text('b2\n')
        built, result = build()
        self.assertEqual((built, result.splitlines()[:2]), (['app', 'local'], ['a1', 'b2']))
        (project / 'vendor/dir-a/lib/a.txt').write_text('a2\n')
        built, result = build()
        self.assertEqual((built, result.splitlines()[:2]), (['app', 'local'], ['a2', 'b2']))

        # A local tarball edited since pnpm install no longer matches the lockfile.
        (project / 'vendor/c.tgz').write_bytes(data.getvalue() + b'\0')
        self.assertIn('vendor/c.tgz does not match pnpm-lock.yaml; run pnpm install', self.cli('package', '--locked', cwd=project, code=1))
        (project / 'vendor/c.tgz').write_bytes(data.getvalue())

        # Paths outside the workspace are refused.
        for old, new in [('directory: vendor/dir-a', 'directory: ../outside'), ('link-b: link:vendor/link-b', 'link-b: link:../outside'),
                         ('link-b: link:vendor/link-b', 'link-b: link:/etc'), ('tarball: file:vendor/c.tgz', 'tarball: file:../c.tgz')]:
            (project / 'pnpm-lock.yaml').write_text(lock.replace(old, new))
            self.assertIn('UnsupportedPnpmDependency', self.cli('lock', cwd=project, code=1), new)

    def test_pnpm_many_links(self):
        # More links than bwrap accepts as arguments.
        project = self.work / 'many'
        (project / 'vendor/x').mkdir(parents=True)
        (project / 'vendor/x/package.json').write_text('{"name":"x","version":"1.0.0"}')
        (project / 'package.json').write_text('{"name":"many","version":"1.0.0"}')
        deps = ''.join(f'      p{i}:\n        specifier: link:vendor/x\n        version: link:vendor/x\n' for i in range(5000))
        (project / 'pnpm-lock.yaml').write_text(f"lockfileVersion: '9.0'\n\nimporters:\n\n  .:\n    dependencies:\n{deps}")
        subprocess.run(['git', 'init', '-q', project], check=True)
        self.cli('import', 'pnpm', cwd=project)
        manifest = json.loads((project / 'six.json').read_text())
        manifest['build']['argv'] = ['/bin/sh', '-c', 'ls node_modules | wc -l > /tmp/out/result; cat node_modules/p4999/package.json >> /tmp/out/result']
        (project / 'six.json').write_text(json.dumps(manifest))
        self.cli('lock', cwd=project)
        log = self.cli('package', '--locked', cwd=project)
        found = re.search(r'^artifact many@1.0.0/result: (\S+)$', log, re.M)
        self.assertEqual((project / found[1]).read_text(), '5000\n{"name":"x","version":"1.0.0"}')

    def test_pnpm_member_builds(self):
        project = self.work / 'members'
        lock = textwrap.dedent("""\
            lockfileVersion: '9.0'

            importers:

              .:
                dependencies:
                  app:
                    specifier: workspace:*
                    version: link:packages/app

              packages/app:
                dependencies:
                  mid:
                    specifier: workspace:*
                    version: link:../mid

              packages/base: {}

              packages/mid:
                dependencies:
                  base:
                    specifier: workspace:*
                    version: link:../base
            """)
        # base generates a declaration in src and a file in generated/ before
        # its build; app reads both through mid, which has no build script.
        members = {'app': {'name': '@x/app', 'version': '1.0.0', 'scripts': {
                       'build': 'mkdir -p dist && for f in ../base/src/gen.d.ts ../base/generated/note.txt ../base/dist/out.txt; do cat $f || echo missing; done > dist/seen.txt'}},
                   'mid': {'name': '@x/mid', 'version': '0.0.0'},
                   'base': {'name': '@x/base', 'version': '2.0.0', 'scripts': {
                       'typegen': 'mkdir -p generated && echo fresh-decl > src/gen.d.ts && echo fresh-note > generated/note.txt',
                       'build': 'mkdir -p dist && echo fresh-dist > dist/out.txt'}}}
        for name, info in members.items():
            (project / 'packages' / name / 'src').mkdir(parents=True)
            (project / 'packages' / name / 'package.json').write_text(json.dumps(info))
            (project / 'packages' / name / 'src/index.js').write_text('')
        subprocess.run(['git', 'init', '-q', project], check=True)
        (project / '.gitignore').write_text('dist/\ngen.d.ts\n')
        (project / 'pnpm-lock.yaml').write_text(lock)
        turbo = {'tasks': {'build': {'dependsOn': ['typegen', '^build'], 'outputs': ['dist/**']}, 'typegen': {'dependsOn': ['^build']}}}
        (project / 'turbo.json').write_text(json.dumps(turbo))
        (project / 'package.json').write_text(json.dumps({'name': 'ws', 'version': '0.1.0'}))
        self.cli('import', 'pnpm', cwd=project)
        manifest = json.loads((project / 'six.json').read_text())
        manifest['build']['argv'] = ['/bin/sh', '-c', 'cat packages/base/src/gen.d.ts packages/app/dist/seen.txt > /tmp/out/result']
        (project / 'six.json').write_text(json.dumps(manifest))
        self.assertIn('locked 3 packages', self.cli('lock', cwd=project))
        # Each member with a build script is a package; app reaches base through
        # mid, which has none. The owner depends on every member.
        self.assertEqual({p['id']: p['dependencies'] for p in json.loads((project / 'six.lock').read_text())['packages']}, {
            'x-base@2.0.0': [], 'x-app@1.0.0': ['x-base@2.0.0'], 'ws@0.1.0': ['x-app@1.0.0', 'x-base@2.0.0']})
        self.assertEqual(json.loads((project / 'six.json').read_text()), manifest)

        # A stale checkout: its generated files never reach an action.
        stale = {'packages/base/src/gen.d.ts': 'stale-decl\n', 'packages/base/dist/out.txt': 'stale-dist\n'}
        for path, text in stale.items():
            (project / path).parent.mkdir(parents=True, exist_ok=True)
            (project / path).write_text(text)
        def build():
            log = self.cli('package', '--locked', cwd=project)
            found = re.search(r'^(?:artifact ws@0.1.0/result|cache hit ws@0.1.0): (\S+?)(?:/result)?$', log, re.M)
            return log, (project / found[1] / 'result').read_text()
        # Without declared typegen outputs, base publishes the .d.ts it wrote, not generated/.
        log, result = build()
        self.assertEqual(result, 'fresh-decl\nfresh-decl\nmissing\nfresh-dist\n')
        turbo['tasks']['typegen']['outputs'] = ['generated/**', 'src/gen.d.ts']
        (project / 'turbo.json').write_text(json.dumps(turbo))
        log, result = build()
        self.assertEqual(result, 'fresh-decl\nfresh-decl\nfresh-note\nfresh-dist\n')
        self.assertEqual({path: (project / path).read_text() for path in stale}, stale)
        self.assertFalse((project / 'packages/base/generated').exists())
        # The clean checkout has the same keys.
        for path in stale:
            (project / path).unlink()
        log, again = build()
        self.assertEqual((again, log.count('cache hit'), log.count('building ')), (result, 3, 0))
        # Outputs must stay inside the member.
        turbo['tasks']['typegen']['outputs'] = ['../app/src']
        (project / 'turbo.json').write_text(json.dumps(turbo))
        self.assertIn('UnsupportedTurboOutput', self.cli('lock', cwd=project, code=1))

    def test_tasks_and_captured_output(self):
        project = self.work / 'tasks'
        for name in ('app', 'dep'):
            (project / name).mkdir(parents=True)
        shutil.copy(ROOT / 'bootstrap.lock', project)
        (project / 'six.json').write_text(json.dumps({'root': {'name': 'app', 'version': '1.0.0'}, 'members': ['app', 'dep']}))
        zig = {'toolchain': 'bootstrap.lock', 'env': [{'name': 'HOME', 'value': '/tmp'}, {'name': 'ZIG_LIB_DIR', 'value': '/lib'}]}
        run = lambda source: dict(zig, argv=['/zig', 'run', '-target', 'x86_64-linux-musl', '-lc', source], sources=[source], stdout=True)
        (project / 'dep/data.c').write_text('dep-data\n')
        (project / 'dep/six.json').write_text(json.dumps({'name': 'dep', 'version': '1.0.0', 'build': dict(
            zig, argv=['/zig', 'cc', '-E', '-P', 'data.c', '-o', '/tmp/out/result'], sources=['data.c'])}))
        (project / 'app/scan.c').write_text('#include <stdio.h>\nint main(void) { puts("[{\\"name\\": \\"dep\\", \\"version\\": \\"1.0.0\\"}]"); }\n')
        (project / 'app/check.c').write_text(textwrap.dedent("""\
            #include <stdio.h>
            int main(void) {
              char line[64] = "";
              FILE *f = fopen("deps/dep", "r");
              if (!f || !fgets(line, sizeof line, f)) return 1;
              printf("checked %s", line);
            }
            """))
        (project / 'app/fail.c').write_text('#include <stdio.h>\nint main(void) { puts("bad thing"); return 1; }\n')
        (project / 'app/six.json').write_text(json.dumps({
            'name': 'app', 'version': '1.0.0', 'discover': run('scan.c'),
            'build': dict(zig, argv=['/zig', 'cc', '-E', '-P', 'check.c', '-o', '/tmp/out/result'], sources=['check.c']),
            'tasks': {'check': run('check.c'), 'fail': run('fail.c')}}))

        log = self.cli('run', 'check', cwd=project / 'app')
        result = project / log.split('artifact app@1.0.0:check/result: ')[1].splitlines()[0]
        self.assertEqual(result.read_text(), 'checked dep-data\n')
        self.assertNotIn('checked dep-data', log)
        self.assertIn('bad thing', self.cli('run', 'fail', cwd=project, code=1))
        self.assertIn('app@1.0.0 has no task lint', self.cli('run', 'lint', cwd=project, code=1))
        self.assertIn('UnknownTask', self.cli('run', 'lint', cwd=project, code=1))
        self.cli('lock', cwd=project)
        self.sock = project / '.out/executor.sock'
        self.serve(cwd=project)
        warm = self.cli('run', 'check', '--frozen', cwd=project)
        self.assertEqual(warm.count('cache hit '), 3)  # scanner, dep and task; not the root build
        self.assertIn('cache hit app@1.0.0:check', warm)
        self.assertIn('artifact app@1.0.0/result', self.cli('package', '--frozen', cwd=project))

    def test_https_sources(self):
        payload = b'"from HTTPS"\n'
        server, env, base, requests = self.https({'/message.c': payload})
        url = base + '/message.c'
        digest = hashlib.sha256(payload).hexdigest()
        source = {'path': 'message.c', 'url': url, 'sha256': digest}
        manifest = self.work / 'packages/world/six.json'
        spec = json.loads(manifest.read_text())
        spec['downloads'] = [source]
        manifest.write_text(json.dumps(spec))
        (self.work / 'six.json').write_text(json.dumps({
            'members': ['packages/world'], 'root': {'name': 'world', 'version': '0.2.3'}}))
        self.cli('lock', env=env)
        lock = self.work / 'six.lock'
        self.assertEqual(json.loads(lock.read_text())['packages'][0]['downloads'], [source])
        cached = self.out / 'sources' / digest
        self.assertEqual(cached.read_bytes(), payload)
        cached.write_bytes(b'corrupt')
        log = self.cli('package', '--locked', env=env)
        result = self.work / log.split('artifact world@0.2.3/result: ')[1].splitlines()[0]
        self.assertEqual(result.read_bytes().strip(), payload.strip())
        self.assertEqual(requests, ['/message.c', '/message.c'])
        source['sha256'] = '0' * 64
        manifest.write_text(json.dumps(spec))
        self.assertIn('StaleLock', self.cli('package', '--locked', code=1, env=env))
        self.assertEqual(len(requests), 2)
        self.assertIn('SourceChecksumMismatch', self.cli('lock', code=1, env=env))
        self.assertEqual(list(cached.parent.iterdir()), [cached])
        server.shutdown()
        server.server_close()
        source['sha256'] = digest
        source['url'] = 'http://127.0.0.1/message.c'
        manifest.write_text(json.dumps(spec))
        self.assertIn('InvalidSourceUrl', self.cli('package', code=1))
        source['url'] = url
        manifest.write_text(json.dumps(spec))
        self.assertIn('cache hit world@', self.cli('package', '--locked'))

    def test_parallel_discovery(self):
        # Hold one scanner until the other scanner's discovered package builds.
        # A scheduler that waits for a whole round of scans will time out here.
        wrapper = self.work / 'bwrap'
        wrapper.write_text(f'''#!/bin/bash
set -eu
case "$*" in
  *-DSCAN*)
    touch .out/arrived-$$
    for i in {{1..200}}; do
      arrivals=(.out/arrived-*)
      if (( ${{#arrivals[@]}} == 2 )); then break; fi
      sleep .025
    done
    (( ${{#arrivals[@]}} == 2 )) || exit 1
    if [[ "$*" == *-DHOLD* ]]; then
      for i in {{1..200}}; do
        [[ -f .out/world-built ]] && break
        sleep .025
      done
      [[ -f .out/world-built ]] || exit 1
    fi;;
  *-DWORLD*)
    {shutil.which('bwrap')} "$@"
    touch .out/world-built
    exit 0;;
esac
exec {shutil.which('bwrap')} "$@"
''')
        wrapper.chmod(0o755)
        env = dict(os.environ, PATH=f"{self.work}:{os.environ['PATH']}", SIX_JOBS='2')
        root = self.work / 'packages/welcome/six.json'
        spec = json.loads(root.read_text())
        del spec['discover']
        spec['dependencies'] = [{'name': name, 'version': '^1.0.0'} for name in ('hello', 'goodbye')]
        spec['build'] = json.loads((self.work / 'packages/world/six.json').read_text())['build']
        (root.parent / 'message.c').write_text('#include "deps/hello"\n#include "deps/goodbye"\n')
        root.write_text(json.dumps(spec))
        other = self.work / 'packages/goodbye/six.json'
        spec = json.loads(other.read_text())
        spec['discover'] = json.loads((self.work / 'packages/hello/six.json').read_text())['discover']
        spec['discover']['argv'].insert(2, '-DHOLD')
        other.write_text(json.dumps(spec))
        (other.parent / 'message.c').write_text('#ifdef SCAN\n[]\n#else\n"Goodbye!"\n#endif\n')
        world = self.work / 'packages/world/six.json'
        spec = json.loads(world.read_text())
        spec['build']['argv'].insert(2, '-DWORLD')
        world.write_text(json.dumps(spec))
        cold = self.cli('package', env=env)
        self.assertEqual(len(list(self.out.glob('arrived-*'))), 2)
        self.assertEqual(cold.count('building world@'), 1)
        result = self.work / cold.split('artifact welcome@1.0.0/result: ')[1].splitlines()[0]
        self.assertEqual(result.read_text().strip().splitlines(), ['"Hello, "', '"world!"', '"Goodbye!"'])
        self.assertEqual(self.cli('package').count('cache hit '), 6)
        # Locking must skip package builds and produce identical bytes under
        # both scanner completion orders, even from an empty store.
        locks = []
        for held, first in [('goodbye', 'hello'), ('hello', 'goodbye')]:
            shutil.rmtree(self.out / 'store')
            wrapper.write_text(f'''#!/bin/bash
set -eu
[[ "$*" == *-DSCAN* ]] || exit 1
if [[ "$*" == *-DHOLD* ]]; then name=goodbye; else name=hello; fi
if [[ $name == {held} ]]; then
  for i in {{1..200}}; do
    grep -q 'building discover:{first}@' .out/lock.log && break
    sleep .025
  done
  grep -q 'building discover:{first}@' .out/lock.log || exit 1
fi
exec {shutil.which('bwrap')} "$@"
''')
            with (self.out / 'lock.log').open('w+') as output:
                subprocess.run([SIX, 'lock'], cwd=self.work, env=env, stdout=output, check=True, timeout=30)
                output.seek(0)
                log = output.read()
            self.assertLess(log.index(f'building discover:{first}@'), log.index(f'building discover:{held}@'))
            locks.append((self.work / 'six.lock').read_bytes())
        self.assertEqual(*locks)
        self.assertEqual(self.cli('package', '--locked').count('cache hit '), 2)
        self.serve()
        (other.parent / 'message.c').write_text('#ifdef SCAN\n[]\n#else\n#error broken\n#endif\n')
        failed = self.cli('package', code=1)
        self.assertIn('BuildFailed', failed)
        self.assertNotIn('building welcome@', failed)
        self.assertFalse(list((self.out / 'work').glob('*.inputs')))
        (other.parent / 'message.c').write_text('#ifdef SCAN\n[]\n#else\n"Fixed!"\n#endif\n')
        self.assertIn('building welcome@', self.cli('package'))

    def test_init(self):
        project = self.work / 'starter'
        project.mkdir()
        git = ['git', '-c', 'user.name=six', '-c', 'user.email=six@example.invalid', '-c', 'commit.gpgsign=false']
        subprocess.run([*git, 'init', '-q', project], check=True)
        (project / '.gitignore').write_text('node_modules')
        self.assertIn('InvalidPackageName', self.cli('init', '../bad', cwd=project, code=1))
        (project / 'six.json').write_text('keep me')
        self.cli('init', 'sample', cwd=project, code=1)
        self.assertEqual((project / 'six.json').read_text(), 'keep me')
        self.assertEqual(sorted(p.name for p in project.iterdir()), ['.git', '.gitignore', 'six.json'])
        (project / 'six.json').unlink()
        self.cli('init', 'sample', cwd=project)
        self.assertEqual((project / '.gitignore').read_text(), 'node_modules\n.out/\n')
        self.cli('init', 'other', cwd=project, code=1)
        subprocess.run([*git, 'add', '-A'], cwd=project, check=True)
        subprocess.run([*git, 'commit', '-qm', 'Adopt six'], cwd=project, check=True)

        # A clone has no .out; an empty cache needs the network, then links.
        clone = self.work / 'clone'
        subprocess.run(['git', 'clone', '-q', project, clone], check=True)
        empty = dict(os.environ, XDG_CACHE_HOME=str(self.work / 'empty'))
        self.assertIn('run six fetch while online', self.cli('package', '--frozen', cwd=clone / 'app', env=empty, code=1))
        log = self.cli('package', '--frozen', cwd=clone / 'app')
        binary = clone / log.split('artifact sample@0.1.0/result: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary], stderr=subprocess.STDOUT), b'Hello, Six!\n')
        [tools] = (clone / '.out/toolchains').iterdir()
        self.assertEqual(tools.resolve(), (ROOT / '.out/toolchains' / tools.name).resolve())
        self.assertIn('cache hit sample@', self.cli('package', '--locked', cwd=clone))
        self.assertEqual(subprocess.run(['git', 'status', '--porcelain'], cwd=clone, capture_output=True,
                                        text=True, check=True).stdout, '')

    def test_windows_packages(self):
        project = self.work / 'windows'
        project.mkdir()
        self.cli('init', 'sample', cwd=project)
        lock = (project / 'six.lock').read_bytes()
        for target, machine in [('windows-x86_64', 0x8664), ('windows-aarch64', 0xaa64)]:
            log = self.cli('package', '--locked', '--target', target, cwd=project)
            binary = project / log.split('artifact sample@0.1.0/result.exe: ')[1].splitlines()[0]
            data = binary.read_bytes()
            self.assertEqual(data[:2], b'MZ')
            pe = int.from_bytes(data[60:64], 'little')
            self.assertEqual(data[pe:pe+4], b'PE\0\0')
            self.assertEqual(int.from_bytes(data[pe+4:pe+6], 'little'), machine)
            warm = self.cli('package', '--frozen', '--target', target, cwd=project)
            self.assertIn(f'cache hit sample@0.1.0: {binary.parent.relative_to(project)}', warm)
        self.assertEqual((project / 'six.lock').read_bytes(), lock)
        # Windows host locks ride along for native Windows builds, and Linux
        # refuses one before downloading anything.
        self.assertTrue((project / 'windows-x86_64.lock').read_text().startswith('# host windows-x86_64\n'))
        self.assertTrue((project / 'windows-aarch64.lock').read_text().startswith('# host windows-aarch64\n'))
        manifest = json.loads((project / 'app/six.json').read_text())
        manifest['build']['toolchain'] = 'windows-x86_64.lock'
        (project / 'app/six.json').write_text(json.dumps(manifest))
        self.assertIn('ToolchainNeedsWindowsHost', self.cli('package', '--locked', cwd=project, code=1))
        self.assertFalse(any((project / '.out/toolchains').glob('*/root/zig.exe')))

    def test_add_and_update(self):
        self.serve()
        root = self.work / 'packages/welcome/six.json'
        lock = self.work / 'six.lock'
        before = root.read_bytes(), lock.read_bytes()
        for spec, reason in [('unknown@1.0.0', 'UnresolvedPackage'), ('config@1.0.0', 'DuplicateDependency'),
                             ('welcome@1.0.0', 'DependencyCycle'), ('world', 'ExpectedNameAtVersion')]:
            self.assertIn(reason, self.cli('add', spec, code=1))
            self.assertEqual((root.read_bytes(), lock.read_bytes()), before)
        lock.unlink()
        lock.mkdir()
        self.cli('add', 'world@^0.2.0', code=1)
        self.assertEqual(root.read_bytes(), before[0])
        lock.rmdir()
        self.cli('add', 'world@^0.2.0', cwd=self.work / 'packages/hello')
        self.assertEqual(json.loads(root.read_text())['dependencies'][-1], {'name': 'world', 'version': '^0.2.0'})
        self.assertIn('world@0.2.3', json.loads(lock.read_text())['packages'][-1]['dependencies'])
        self.cli('fetch')
        workspace = self.work / 'six.json'
        spec = json.loads(workspace.read_text())
        spec['members'].append('upgrade')
        workspace.write_text(json.dumps(spec))
        shutil.copytree(self.work / 'packages/world', self.work / 'upgrade')
        path = self.work / 'upgrade/six.json'
        path.write_text(path.read_text().replace('0.2.3', '0.2.9'))
        self.cli('update')
        self.assertIn('world@0.2.9', lock.read_text())
        self.assertNotIn('world@0.2.3', lock.read_text())
        self.cli('fetch')

    def test_workspace_discovery(self):
        nested = self.work / 'packages/hello/src/subdir'
        nested.mkdir(parents=True)
        self.assertIn('building //app:generate', self.cli('build', 'internal', cwd=nested))
        self.plan.unlink()
        (self.work / 'six.lock').unlink()
        self.assertIn('locked 4 packages', self.cli('lock', cwd=nested))
        self.assertTrue((self.work / 'six.lock').exists())
        server = self.serve(cwd=nested)
        self.assertIn(f'pid {server.pid}:', self.cli('status', cwd=self.work / 'demo'))
        self.assertIn('verified sources for 4 packages', self.cli('fetch', cwd=nested))
        self.cli('stop', cwd=nested)
        self.assertEqual(server.wait(timeout=5), 0)
        self.assertFalse(list((self.work / 'packages').rglob('.out')))

        (nested / '.git').touch()
        self.assertIn('WorkspaceNotFound', self.cli('lock', cwd=nested, code=1))
        self.assertFalse((nested / '.out').exists())
        (nested / 'six.json').write_text('{"root":{"name":"other","version":"1.0.0"}}')
        self.assertIn('UnresolvedPackage', self.cli('lock', cwd=nested, code=1))
        (nested / 'six.json').unlink()
        (nested / 'six.json').symlink_to(self.work / 'six.json')
        self.assertIn('NonRegularFile', self.cli('lock', cwd=nested, code=1))

    def test_target_dependent_discovery(self):
        # A target-aware dependency supplies data to the native scanner.
        config = self.work / 'packages/config/six.json'
        spec = json.loads(config.read_text())
        spec['build']['argv'][2:2] = ['-target', '{target}']
        config.write_text(json.dumps(spec))
        source = config.parent / 'config.c'
        source.write_text(source.read_text().replace('#if ARRIVING', '#ifndef __aarch64__'))
        lock = self.work / 'six.lock'
        pinned = lock.read_bytes()
        self.cli('fetch')
        target = ['--target', 'linux-aarch64']
        self.assertIn('StaleLock', self.cli('package', '--locked', *target, code=1))
        self.assertEqual(lock.read_bytes(), pinned)
        log = self.cli('update', *target)
        self.assertIn('host=linux-x86_64 target=linux-aarch64', log)
        self.assertIn('host=linux-x86_64 target=linux-x86_64 after config@', log)
        self.assertIn('goodbye@1.0.0', lock.read_text())
        self.assertNotIn('hello@', lock.read_text())
        self.cli('fetch', *target)
        self.assertIn('StaleLock', self.cli('fetch', code=1))

    def test_cross_packages(self):
        lock = self.work / 'six.lock'
        pinned = lock.read_bytes()
        self.assertIn('UnsupportedTarget', self.cli('package', '--target', 'bogus', code=1))
        self.cli('lock', '--target', 'linux-aarch64')
        self.assertEqual(lock.read_bytes(), pinned)
        self.serve()
        self.cli('fetch', '--target', 'linux-riscv64')
        outputs = set()
        for arch, machine in [('aarch64', 183), ('riscv64', 243), ('x86_64', 62)]:
            target = f'linux-{arch}'
            log = self.cli('package', '--target', target, '--locked')
            self.assertIn(f'host=linux-x86_64 target={target}', log)
            self.assertIn('cache hit discover:welcome@', log)
            binary = self.work / log.split('artifact welcome@1.0.0/result: ')[1].splitlines()[0]
            outputs.add(binary)
            # ELF64 little-endian, with e_machine at byte 18.
            header = binary.read_bytes()[:20]
            self.assertEqual(header[:6], b'\x7fELF\x02\x01')
            self.assertEqual(int.from_bytes(header[18:20], 'little'), machine)
            warm = self.cli('package', '--frozen', '--target', target)
            self.assertEqual(warm.count('cache hit '), 6)
            self.assertIn(str(binary.parent.relative_to(self.work)), warm)
        self.assertEqual(len(outputs), 3)
        self.assertEqual(lock.read_bytes(), pinned)
        path = self.work / 'packages/welcome/six.json'
        path.write_text(path.read_text().replace('{target}', 'x86_64-linux-musl'))
        self.assertIn('RootRecipeMissingTarget', self.cli('package', '--target', 'linux-aarch64', code=1))

    def test_dynamic_packages(self):
        self.serve()
        self.plan.unlink()  # No host configuration or evaluation-time command.
        cold = self.cli('package')
        self.assertEqual(cold.count('building '), 6, cold)
        self.assertNotIn('goodbye@', cold)
        binary = self.work / cold.split('artifact welcome@1.0.0/result: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary]), b'Hello, world!\n')
        warm = self.cli('package', '--locked')
        self.assertEqual(warm.count('cache hit '), 6, warm)
        self.assertIn('cache hit discover:hello@1.2.0', warm)
        self.assertIn('6 cache hits, 6 actions run', self.cli('status'))

        config = self.work / 'packages/config/config.c'
        original = config.read_text()
        config.write_text(original + '// same generated selection\n')
        log = self.cli('package', '--locked')
        self.assertEqual(log.count('cache hit '), 5, log)
        self.assertIn('building config@', log)

        config.write_text(original.replace('ARRIVING 1', 'ARRIVING 0'))
        lock = self.work / 'six.lock'
        before = lock.read_bytes()
        stale = self.cli('package', '--locked', code=1)
        self.assertIn('StaleLock', stale)
        self.assertNotIn('building welcome@', stale)
        self.assertEqual(lock.read_bytes(), before)
        self.assertIn('locked 3 packages', self.cli('lock'))
        changed = self.cli('package', '--locked')
        self.assertNotIn('hello@', changed)
        self.assertNotIn('world@', changed)
        binary = self.work / changed.split('artifact welcome@1.0.0/result: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([binary]), b'Goodbye!\n')
        config.write_text(original)
        self.cli('lock')
        self.assertEqual(lock.read_bytes(), before)

    def test_version_selection_and_pins(self):
        workspace = self.work / 'six.json'
        spec = json.loads(workspace.read_text())
        lock = self.work / 'six.lock'
        pinned = lock.read_bytes()
        for version in ['0.2.10', '0.3.0', '0.2.9']:
            directory = f'packages/world-{version}'
            spec['members'].append(directory)
            shutil.copytree(self.work / 'packages/world', self.work / directory)
            path = self.work / directory / 'six.json'
            path.write_text(path.read_text().replace('0.2.3', version))
        spec['members'].reverse()
        workspace.write_text(json.dumps(spec))
        # Resolve the same diamond through two independent constraints.
        path = self.work / 'packages/welcome/six.json'
        manifest = json.loads(path.read_text())
        manifest['dependencies'].append({'name': 'world', 'version': '0.2.3'})
        path.write_text(json.dumps(manifest))
        self.assertIn('StaleLock', self.cli('package', '--locked', code=1))
        self.assertEqual(lock.read_bytes(), pinned)
        self.cli('lock')
        ids = [p['id'] for p in json.loads(lock.read_text())['packages']]
        self.assertEqual(ids, ['config@1.0.0', 'world@0.2.3', 'world@0.2.10', 'hello@1.2.0', 'welcome@1.0.0'])
        manifest['dependencies'].pop()
        path.write_text(json.dumps(manifest))
        lock.write_bytes(pinned)
        log = self.cli('package', '--locked')
        self.assertIn('after world@0.2.3', log)
        self.assertIn('cache hit world@0.2.3', log)
        self.assertNotIn('world@0.2.10', log)

    def test_release_boundaries(self):
        workspace = self.work / 'six.json'
        spec = json.loads(workspace.read_text())
        manifest = json.loads((self.work / 'packages/world/six.json').read_text())
        for version in ['0.0.2', '0.0.3', '1.2.3', '1.10.1', '2.0.0']:
            path = self.work / version
            path.mkdir()
            (path / 'six.json').write_text(json.dumps(dict(manifest, version=version)))
            spec['members'].append(version)
        for requirement, expected in [('^0.0.2', '0.0.2'), ('^1.2.3', '1.10.1'), ('1.2.3', '1.2.3')]:
            spec['root'] = dict(name='world', version=requirement)
            workspace.write_text(json.dumps(spec))
            self.cli('lock')
            self.assertEqual(json.loads((self.work / 'six.lock').read_text())['root'], f'world@{expected}')
        spec['root']['version'] = '^0.0.2'
        workspace.write_text(json.dumps(spec))
        self.assertIn('StaleLock', self.cli('fetch', code=1))

    def test_bad_discovery(self):
        self.serve()
        source = self.work / 'packages/hello/message.c'
        lock = self.work / 'six.lock'
        pinned = lock.read_bytes()
        (source.parent / 'private.h').write_text('[]')
        for output, reason in [
                ('[{"name":"welcome","version":"1.0.0"}]', 'DependencyCycle'),
                ('[{"name":"world","version":"^0.3.0"}]', 'UnresolvedPackage'),
                ('[{"name":"world","version":"0.2.3"},{"name":"world","version":"^0.2.0"}]', 'DuplicateDependency'),
                ('[{"name":"world","version":"0.2.3","argv":[]}]', 'UnknownField'),
                ('[{"name":"../world","version":"0.2.3"}]', 'InvalidPackageName'),
                ('#include "private.h"', 'BuildFailed')]:
            source.write_text(output)
            self.assertIn(reason, self.cli('lock', code=1))
            self.assertEqual(lock.read_bytes(), pinned)
        source.write_text('[]')
        self.assertIn('locked 3 packages', self.cli('lock'))

    def test_incremental_discovery(self):
        # More scanners than slots, all sharing the same prerequisite and
        # discovering the same leaf. Only the prerequisite runs during lock.
        spec = json.loads((self.work / 'packages/hello/six.json').read_text())
        root = self.work / 'packages/welcome/six.json'
        workspace = json.loads((self.work / 'six.json').read_text())
        names = [f'branch{i}' for i in range(8)]
        for name in names:
            path = self.work / name
            path.mkdir()
            workspace['members'].append(name)
            (path / 'six.json').write_text(json.dumps(dict(spec, name=name, dependencies=[
                {'name': 'config', 'version': '1.0.0'}])))
            (path / 'message.c').write_text('[{"name":"world","version":"0.2.3"}]')
        (self.work / 'six.json').write_text(json.dumps(workspace))
        root.write_text(json.dumps(dict(spec, name='welcome', version='1.0.0', discover=None,
                                       dependencies=[{'name': n, 'version': '1.2.0'} for n in names])))
        (root.parent / 'message.c').write_text('[]')
        snapshot = self.out / 'graph.bin'
        snapshot.write_bytes(b'Roc plan snapshot')
        # The first three scanners must overlap, but a fourth cannot join them.
        wrapper = self.work / 'bwrap'
        wrapper.write_text(f'''#!/bin/bash
set -eu
if [[ "$*" == *-DSCAN* ]]; then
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
        log = self.cli('lock', env=env)
        self.assertEqual(log.count('building '), len(names) + 1, log)
        self.assertEqual(log.count('building config@'), 1)
        built = self.cli('package', '--locked', env=dict(os.environ, SIX_JOBS='1'))
        self.assertEqual(built.count('building world@'), 1)
        self.assertEqual(built.count('building '), len(names) + 2)
        self.assertEqual(built.count('cache hit '), len(names) + 1)
        self.assertEqual(built.count('[discovery:action]'), len(names))
        self.assertEqual(snapshot.read_bytes(), b'Roc plan snapshot')

    def test_job_limit(self):
        for value in ['0', '257', 'auto']:
            log = self.cli('lock', env=dict(os.environ, SIX_JOBS=value), code=1)
            self.assertIn('InvalidJobLimit', log)
        self.serve()
        expected = os.environ.get('SIX_JOBS', min(8, len(os.sched_getaffinity(0))))
        self.assertIn(f'job limit {expected}', self.cli('status', env=dict(os.environ, SIX_JOBS='99')))

    def test_discovery_order_and_shared_dependency(self):
        source = self.work / 'packages/hello/message.c'
        deps = [{'name': 'world', 'version': '^0.2.0'}, {'name': 'config', 'version': '1.0.0'}]
        source.write_text(json.dumps(deps))
        self.cli('lock')
        lock = self.work / 'six.lock'
        first = lock.read_bytes()
        entries = json.loads(first)['packages']
        self.assertEqual(len(entries), 4)
        self.assertEqual(entries[2]['dependencies'], ['config@1.0.0', 'world@0.2.3'])
        source.write_text(json.dumps(deps[::-1]))
        self.cli('lock')
        self.assertEqual(lock.read_bytes(), first)

    def test_invalid_manifests(self):
        path = self.work / 'packages/goodbye/six.json'
        manifest = json.loads(path.read_text())
        for fields, reason in [({'version': '01.0.0'}, 'InvalidVersion'),
                               ({'name': 'welcome'}, 'DuplicatePackage'),
                               ({'name': 'bad/name'}, 'InvalidPackageName'),
                               ({'typo': True}, 'UnknownField')]:
            path.write_text(json.dumps({**manifest, **fields}))
            self.assertIn(reason, self.cli('lock', code=1))
        path.unlink()
        path.symlink_to('../hello/six.json')
        self.assertIn('NonRegularFile', self.cli('package', code=1))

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
        self.assertEqual(list((self.out / 'store').glob('*/test.txt')), [report])
        log = self.cli('build', 'docs')
        changed = self.work / log.split('artifact //app:docs/README.md: ')[1].splitlines()[0]
        self.assertIn('    wrong', changed.read_text())

    def test_cargo_crates(self):
        app = self.work / 'examples/cargo/app/Cargo.toml'
        lock = self.work / 'examples/cargo/Cargo.lock'
        crates = lambda log, verb: sorted(re.findall(rf'{verb} //cargo:(\w+)@', log))

        def run(log):
            binary = self.work / log.split('//cargo:app@0.1.0/app: ')[1].splitlines()[0]
            return subprocess.check_output([binary / 'app' if binary.is_dir() else binary], text=True)

        first = self.cli('build', 'crates')
        self.assertEqual(crates(first, 'building'), ['app', 'formal', 'itoa', 'words'])
        self.assertNotIn('casual', first)
        warm = self.cli('build', 'crates')
        self.assertNotIn('building //', warm)
        self.assertEqual(warm.count('cache hit '), 10)
        self.assertEqual(run(warm), 'Good evening, Six! (3 letters)\n')

        # Without a network, the verified crate rebuilds everything else.
        curl = self.work / 'bin/curl'
        curl.parent.mkdir()
        curl.write_text('#!/bin/sh\nexit 7\n')
        curl.chmod(0o755)
        offline = dict(os.environ, PATH=f"{curl.parent}:{os.environ['PATH']}")
        shutil.rmtree(self.out / 'store')
        log = self.cli('build', 'crates', env=offline)
        self.assertIn('cache hit //crates.io:itoa@1.0.5', log)
        self.assertEqual(crates(log, 'building'), ['app', 'formal', 'itoa', 'words'])
        self.assertEqual(run(self.cli('build', 'crates', env=offline)), 'Good evening, Six! (3 letters)\n')
        shutil.rmtree(self.out / 'sources')
        self.assertIn('SourceFetchFailed', self.cli('build', 'crates', env=offline, code=1))

        # An unselected crate changes Cargo's input but not its plan.
        casual = self.work / 'examples/cargo/casual/src/lib.rs'
        casual.write_text(casual.read_text().replace('Hey', 'Hiya'))
        self.assertEqual(sorted(re.findall('building (//.*?) ', self.cli('build', 'crates'))), ['//cargo:app:metadata', '//cargo:app:plan'])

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
        workspace.write_text(workspace.read_text() + '[profile.release]\nlto = true\n')
        self.assertIn('link-time optimization is not supported', self.cli('build', 'crates', code=1))

    def test_cargo_scripts(self):
        def crate(name, files, manifest=''):
            root = self.work / 'ws' / name
            (root / 'src').mkdir(parents=True)
            (root / 'Cargo.toml').write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n{manifest}')
            for path, text in files.items():
                (root / path).write_text(textwrap.dedent(text))

        # `level` is built twice: for app, and unoptimized for the macro.
        crate('level', {'build.rs': 'fn main() { println!("cargo:rustc-env=LEVEL={}", std::env::var("OPT_LEVEL").unwrap()); }',
                        'src/lib.rs': 'pub const LEVEL: &str = env!("LEVEL");'}, 'description = "says \\"level\\""\n')
        crate('shout', {'src/lib.rs': """
            use proc_macro::TokenStream;
            #[proc_macro]
            pub fn shout(_: TokenStream) -> TokenStream { format!("\\"macro {}\\"", level::LEVEL).parse().unwrap() }
            """}, '[lib]\nproc-macro = true\n[dependencies]\nlevel = { path = "../level" }\n')
        # A native library that the script builds in OUT_DIR, beside its sources.
        crate('native', {'triple.rs': '#![no_std] #[no_mangle] pub extern "C" fn triple(x: i32) -> i32 { x.wrapping_mul(3) }',
                         'build.rs': """
            use std::{env, fs, process::Command};
            fn main() {
                let out = env::var("OUT_DIR").unwrap();
                fs::create_dir(format!("{out}/include")).unwrap();
                fs::write(format!("{out}/include/note.txt"), "shared").unwrap();
                let library = format!("{out}/libtriple.a");
                let rustc = Command::new(env::var("RUSTC").unwrap()).args(["--crate-type=rlib", "triple.rs", "-o", &library]).status();
                assert!(rustc.unwrap().success());
                println!("cargo:rustc-link-search=native={out}\\ncargo:rustc-link-lib=static=triple\\ncargo:include-dir={out}/include");
            }
            """, 'src/lib.rs': """
            extern "C" { fn triple(x: i32) -> i32; }
            pub fn go(x: i32) -> i32 { unsafe { triple(x) } }
            """}, 'links = "six-native"\n')
        crate('app', {'build.rs': """
            use std::{env, fs};
            fn main() {
                let note = fs::read_to_string(env::var("DEP_SIX_NATIVE_INCLUDE_DIR").unwrap() + "/note.txt").unwrap();
                let note = format!("pub const NOTE: &str = \\"{note} {}\\";", env::var("CARGO_CFG_TARGET_ENV").unwrap());
                fs::write(env::var("OUT_DIR").unwrap() + "/note.rs", note).unwrap();
                println!("cargo:rustc-cfg=told");
            }
            """, 'src/main.rs': """
            include!(concat!(env!("OUT_DIR"), "/note.rs"));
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

            workspace = { name: "//app", root: "ws", sources: ["app", "level", "native", "shout"], member: "app", binary: "app", features: [] }

            plan = [Build.target({ name: "//app", group: "app", outputs: ["app"] }, Cargo.unit_graph(workspace).and_then(|graph| Cargo.compile(graph.root)))]
            """))
        binary = '//cargo:app@0.1.0/app:chosen'
        log = self.cli('build', 'app')
        built = self.work / log.split(f'artifact {binary}/app: ')[1].splitlines()[0]
        self.assertEqual(subprocess.check_output([built], text=True), '3 macro 0 42 shared musl true\n')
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
        self.assertEqual(subprocess.check_output([built], text=True), 'O3 macro O0 42 shared musl true\n')
        script.write_text('fn main() { panic!("no compiler here"); }')
        self.assertIn('no compiler here', self.cli('build', 'app', code=1))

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
            import pf.Zig

            spec = |name, main, output| { name, main, output, group: "app", root: "zig", sources: [], inputs: [], extra: [], link: [], system: [], optimize: Safe }

            half = Zig.library(spec("//half", "half.zig", "libhalf.a"))

            plan = [half.and_then(|built| Zig.executable({
                ..spec("//app", "main.zig", "app"),
                sources: ["words", "twice.c"],
                extra: ["twice.c"],
                link: [{ built, output: "libhalf.a" }],
            }))]
            """))

        def build():
            log = self.cli('build', 'app')
            store = re.findall(r'(?://app|//app/app): (\.out/store/[0-9a-f]+)', log)[-1]
            return sorted(re.findall('building (//.*?) ', log)), subprocess.run([self.work / store / 'app'], capture_output=True, text=True, check=True).stderr

        self.assertEqual(build(), (['//app', '//half', '//half:object'], 'hello 42 7\n'))
        self.assertEqual(build(), ([], 'hello 42 7\n'))
        (self.work / 'zig/words/words.zig').write_text('pub const hello = "bye";')
        self.assertEqual(build(), (['//app'], 'bye 42 7\n'))
        # A comment leaves the object's bytes alone, so nothing after it runs.
        library = self.work / 'zig/half.zig'
        library.write_text(library.read_text() + '\n// A comment.\n')
        self.assertEqual(build(), (['//half:object'], 'bye 42 7\n'))

    def test_cargo_zig_interop(self):
        shutil.copytree(ROOT / 'examples/interop', self.work / 'examples/interop', ignore=shutil.ignore_patterns('target'))
        built = lambda log: sorted(re.findall('building (//.*?) ', log))

        def run(log, name):
            store = re.findall(rf'(?:/{name}|/link): (\.out/store/[0-9a-f]+)(?:/{name})?$', log, flags=re.M)
            result = subprocess.run([self.work / store[-1] / name], capture_output=True, text=True, check=True)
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

            plan = [
                use("read", "{ ls tree src | wc -l; cat tree/l5000 src/own src/f1; touch tree/new; } > /tmp/out/text", |_| []),
                use("write", "echo changed > tree/pkg/file", |_| []),
                use("escape", "true", |built| [Build.overlay(built, "files", "tree/out")]),
            ]
            """))
        log = self.cli('build', 'read')
        text = (self.work / log.split('artifact //read/text: ')[1].splitlines()[0]).read_text()
        self.assertEqual(text, '10006\nkept\nownf1\n')
        self.assertIn('Read-only file system', self.cli('build', 'write', code=1))
        # An overlay must not write through a link on the host.
        self.assertIn('NonRegularFile', self.cli('build', 'escape', code=1))
        self.assertEqual((self.work / 'src/f1').read_text(), 'stale')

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

            sh = |name, script, inputs, outputs| Build.task("//${name}", name, Run({
                toolchain: "node.lock",
                argv: ["/bin/sh", "-ec", script],
                env: [{ name: "PATH", value: "/bin:/usr/bin" }],
                inputs: [Build.source("src", "src")].concat(inputs),
                outputs,
            }))

            text = [Build.output("text", "text")]

            plan = [
                sh("read", "cd src; { for l in in dir up abs gone; do readlink \\$l; done; cat in dir/file; cat up/secret abs gone 2>/dev/null || echo; } > /tmp/out/text", [], text),
                sh("input", "touch /tmp/out/text", [Build.text("x", "src/up/written")], text),
                sh("beside", "touch /tmp/out/text", [Build.source("plan.roc", "src/up/written")], text),
                sh("output", "true", [], [Build.tree("tree", "src/up/tree")]),
                sh("publish", "cp -r src /tmp/out/text", [], text),
            ]
            """))

        def read():
            log = self.cli('build', 'read')
            return re.findall(r'^building (\S+)', log, re.M), (self.work / re.search(r'^(?:artifact|cache hit) //read(?:/text)?: (\S{75})', log, re.M)[1] / 'text').read_text()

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
        # A repository with only a plan, where Six supplies its platform and locks.
        repo = self.work / 'elsewhere'
        shutil.copytree(ROOT / 'examples/pnpm', repo)
        example = self.plan.read_text().split('pnpm_report = ')[1].split('\n\n')[0]
        (repo / 'plan.roc').write_text(textwrap.dedent("""\
            app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

            import pf.Build
            import pf.Pnpm

            report = EXAMPLE

            plan = [Build.target({ name: "//app", group: "runtime", outputs: ["log", "files"] }, report)]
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
        lock = repo / 'pnpm-lock.yaml'
        text = lock.read_text()
        for old, new, reason in [('sha512-CQpnW', 'sha512-DQpnW', 'SourceChecksumMismatch'),
                                 ('link:../greeting', 'link:../../greeting', 'app uses ../../greeting, which is outside the workspace'),
                                 ("lockfileVersion: '9.0'", "lockfileVersion: '6.0'", 'does not have version 9.0'),
                                 ('{integrity: sha512-CQpnW', '{tarball: https://example.com/x.tgz, integrity: sha512-CQpnW',
                                  "is-odd@3.0.1 is not a local path or a tarball from npm's registry")]:
            self.assertIn(old, text)
            lock.write_text(text.replace(old, new))
            self.assertIn(reason, build(1)[0])

    @unittest.skipUnless(EMULATED, 'needs qemu-user registered for ARM64')
    def test_pnpm_arm64(self):
        repo = self.work / 'elsewhere'
        shutil.copytree(ROOT / 'examples/pnpm', repo)
        example = self.plan.read_text().split('pnpm_report = ')[1].split('\n\n')[0].replace('examples/pnpm', '')
        plan = 'app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }\n\nimport pf.Build\nimport pf.Pnpm\n\nreport = ' + example + '\n\nplan = [Build.target({ name: "//app", group: "runtime", outputs: ["log"] }, report)]\n'
        arm = self.arm64()

        def build(code=0):
            result = subprocess.run([arm, 'build'], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
            self.assertEqual(result.returncode, code, result.stdout)
            return result.stdout

        # The plan names the same locks as on x86-64, and Six picks their ARM64 siblings.
        script = 'node -p "process.arch + (process.report.getReport().header.glibcVersionRuntime ? \' glibc\' : \' musl\')"'
        manifest = repo / 'package.json'
        manifest.write_text(re.sub(r'"start": "(.*)"', lambda found: '"start": ' + json.dumps(found[1] + ' && ' + script), manifest.read_text()))
        for lock, libc in [('node.lock', 'musl'), ('node-glibc.lock', 'glibc')]:
            (repo / 'plan.roc').write_text(plan.replace('node.lock', lock))
            log = build()
            self.assertIn('building //pnpm/app:build', log)
            path = log.split('artifact //pnpm:start/log: ')[1].splitlines()[0]
            self.assertEqual((repo / path).read_text(), f'Hello, pnpm! 3 is odd.\narm64 {libc}\n')
            self.assertNotIn('building //', build())
        shutil.copy(ROOT / 'node.lock', repo / 'node-glibc.lock')
        self.assertIn('node-glibc.lock pins x86-64 tools; add node-glibc-aarch64.lock', build(1))

    def test_pnpm_local_paths(self):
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
            import pf.Pnpm

            all = Pnpm.workspace({
                name: "//local",
                group: "x",
                root: "",
                node: "node.lock",
                integrity: "",
                config: ["pnpm-workspace.yaml", "patches/n.patch"],
                sources: [],
                scripts: ["build"],
                outputs: ["dist"],
                env: [],
            }).and_then(|workspace| Pnpm.run(workspace, { name: "//local:all", group: "x", member: ".", args: ["--silent", "all"], sources: [], outputs: [] }))

            plan = [Build.target({ name: "//all", group: "runtime", outputs: ["log"] }, all)]
            """))

        def build():
            log = self.cli('build', cwd=repo)
            text = (repo / re.search(r'^(?:artifact|cache hit) //local:all(?:/log)?: (\S{75})', log, re.M)[1] / 'log').read_text()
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

            plan = [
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
            ]
            """).replace('PREFIX', base[:-1]).replace('BASE', base).replace('DATA', pin('/data.txt')).replace('KIT', pin('/kit.tgz')))
        (self.work / 'path.txt').write_text('/data.txt')
        log = self.cli('build', 'use', env=env)
        result = self.work / log.split('artifact //use/text: ')[1].splitlines()[0]
        self.assertEqual(result.read_text(), 'pinnedtree+text')
        self.assertEqual(sorted(requests), ['/data.txt', '/kit.tgz'])

        # The digest names the source, so a chosen graph reuses the cached one.
        self.assertIn('cache hit //file', self.cli('build', 'chosen', env=env))
        # The plan already states this one, so no origin needs declaring.
        self.assertIn('building //again', self.cli('build', 'declared', env=env))
        self.assertEqual(len(requests), 2)

        for group in ('undeclared', 'prefix', 'widen'):
            self.assertIn('UndeclaredOrigin', self.cli('build', group, env=env, code=1))
        self.assertEqual(len(requests), 2)
        for corrupt in self.out.glob(f'sources/{pin("/data.txt")}'):
            corrupt.write_bytes(b'corrupt')
        self.assertIn('fetched //file', self.cli('build', 'chosen', env=env))
        shutil.rmtree(self.out / 'sources')
        for group, reason in [('wrong', 'SourceChecksumMismatch'), ('redirect', 'SourceFetchFailed')]:
            self.assertIn(reason, self.cli('build', group, env=env, code=1))
        self.assertEqual(list((self.out / 'sources').iterdir()), [])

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
        for name in ('held', 'unrelated', 'a', 'b'):
            (self.work / f'{name}.txt').write_text(name)
        self.plan.write_text(textwrap.dedent("""\
            app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

            import pf.Build

            cat = |name, group, inputs| Build.task(name, group, Capture({
                toolchain: "node.lock",
                argv: ["/bin/cat"].concat(inputs.map(|input| match input {
                    Source({ path, .. }) => path
                    Artifact({ path, .. }) => path
                    Text({ path, .. }) => path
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
                    read(cat("//quick", "x", [file("a")])).and_then(|_| cat("//unrelated", "x", [file("unrelated")])),
                ]),
            )

            # The choice repeats a target that it has already read.
            again = Build.target({ name: "//again", group: "share", outputs: ["text"] }, read(branches).and_then(|_| join("//twice", "x", [branches, branches])))

            grow : Str -> Build(Build.Built)
            grow = |name| choose(name, "deep", |_| grow("${name}+"))

            waits = cat("//waits", "x", [Build.artifact({ producer: "//cycle" }, "text", "text")])

            loop = cat("//loop", "x", [Build.artifact({ producer: "//loop" }, "text", "text")])

            stranger = cat("//stranger", "x", [Build.artifact({ producer: "//shared" }, "text", "text")])

            plan = [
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
            ]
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
        self.plan.write_text(self.plan.read_text().replace('plan = [', 'plan = [\n    read(held).and_then(|_| held),'))
        self.assertIn('name it with Build.target', self.cli('build', 'share', code=1))

    def test_plan_replacement_and_recovery(self):
        server = self.serve()
        original = self.plan.read_text()
        self.cli('build')
        self.plan.write_text(original.replace('env: [', 'env: [{ name: "FLAVOR", value: "test" }, ', 1))
        log = subprocess.check_output(['bash', 'run.sh'], cwd=self.work, text=True, timeout=30)
        self.assertIn(f'executor pid {server.pid}: building generation 2', log)
        self.assertIn('cache hit //app:generate', log)
        self.assertIn('building //app:server', log)
        for invalid, reason in [(original.replace('[Build.artifact(message, ', '[Build.artifact({ producer: "//missing" }, "x", "x"), Build.artifact(message, '), 'UnknownDependency'),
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
