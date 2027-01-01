"""Exercise project inputs and root isolation through the built driver."""
import base64
import hashlib
import io
import os
from pathlib import Path
import re
import resource
import socket
import subprocess
import tarfile
import tempfile
import threading
import time

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as temp:
    project = Path(temp)
    (project / 'bin').mkdir()
    subprocess.run(['cc', '-static', '-x', 'c', '-', '-o', 'bin/check'], cwd=project, check=True, text=True, input=r'''
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (access("/probe", F_OK) == 0) return 1;
    FILE *input = fopen("/start", "r");
    if (!input || fgetc(input) != 'A') return 2;
    FILE *edit = fopen("/start", "w");
    if (argc == 1) {
        if (edit || access("/usr/bin/result", R_OK)) return 3;
        puts("read only");
        return 0;
    }
    if (!edit || fputs("edited", edit) < 0 || mkdir("/usr/bin", 0755)) return 4;
    FILE *out = fopen("/usr/bin/result", "w");
    if (!out || fputs("result", out) < 0) return 5;
    /* Longer than the pieces a cache passes a result in. */
    FILE *large = fopen("/usr/bin/large", "w");
    if (!large) return 6;
    for (int i = 0; i < 200000; i++) fputc(i * 31 % 251, large);
    return fclose(large) != 0;
}
''')
    (project / 'start').write_bytes(b'A\0\xff')
    platform = os.path.relpath(root / 'runtime/main.roc', project)
    (project / 'plan.roc').write_text('''app [run!] { pf: platform "PLATFORM", roc: "0.1.0" }
import pf.Build
run! : Str => I32
run! = |_| {
    inputs = [Build.source!("bin/check"), Build.source!("start")]
    Build.action!("start", ["/bin/check", "write"], inputs, {root: Writable, env: [], result: Tree("usr"), output: "usr"})
    again = [Build.source!("bin/check"), Build.source!("start"), Build.input("start", "usr", "usr")]
    Build.action!("verify", ["/bin/check"], again, {root: ReadOnly, env: [], result: Stdout, output: "message"})
    Build.finish!({})
}
'''.replace('PLATFORM', platform))
    subprocess.run(['roc', 'build', 'plan.roc', '--output=plan'], cwd=project, check=True)
    (project / 'plan.roc').unlink()
    keys = []
    for mode in ('auto', 'copy'):
        home = project / mode
        env = dict(os.environ, HOME=str(home))
        env.pop('SIX_COPY_ROOT', None)
        if mode == 'copy':
            env['SIX_COPY_ROOT'] = '1'
        command = [root / '.six/six', 'build']
        subprocess.run(['strace', '-qq', '-f', '-s', '4096', '-e', 'execve', '-o', 'trace', *command],
                       cwd=project, env=env, check=True, umask=0o077)
        trace = (project / 'trace').read_text()
        writable, = [line for line in trace.splitlines() if '"/bin/check", "write"' in line and '"--bind"' in line and '= 0' in line]
        if mode == 'copy':
            assert re.search(r'"--bind", "[^"]+/root-[a-f0-9]+", "/"', writable) and '"--overlay-src"' not in trace
        elif '"--tmp-overlay"' in trace and '"probe"]' in trace and 'execve("/probe"' in trace:
            assert '"--overlay"' in writable
        store, = home.glob('.cache/six-0.2/*/store')
        tree, = store.glob('*/usr')
        assert (tree / 'bin/result').read_text() == 'result'
        large = bytes(i * 31 % 251 for i in range(200000))
        assert (tree / 'bin/large').read_bytes() == large
        assert (tree / 'bin').stat().st_mtime_ns == 0
        message, = store.glob('*/message')
        assert message.read_bytes() == b'read only\n'
        assert b'A\0\xff' in [p.read_bytes() for p in store.glob('*/source')]
        keys.append((tree.parent.name, message.parent.name))
        result = subprocess.run(command, cwd=project, env=env, check=True, capture_output=True)
        assert b'unchanged' in result.stderr
    assert keys[0] == keys[1]

    cache = project / 'cache'
    env = dict(os.environ, SIX_CACHE=str(cache), SIX_COPY_ROOT='1')
    # Public test vector from RFC 8032, section 7.1.
    seed = bytes.fromhex('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')
    test_seed = project / 'test-seed'
    test_seed.write_bytes(seed)
    env['SIX_CACHE_PUBLIC_KEY'] = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'

    def fresh(name, tools, directory=cache):
        home = project / name
        result = subprocess.run(['strace', '-qq', '-f', '-e', 'execve', '-o', 'trace', *command], cwd=project, check=True, timeout=60,
                                env=dict(env, HOME=str(home), SIX_CACHE=str(directory)), stderr=subprocess.PIPE, text=True)
        assert (project / 'trace').read_text().count('execve("/bin/check"') == tools, result.stderr
        store, = home.glob('.cache/six-0.2/*/store')
        assert (store / keys[0][0] / 'usr/bin/result').read_bytes() == b'result'
        assert (store / keys[0][0] / 'usr/bin/large').read_bytes() == large
        assert (store / keys[0][1] / 'message').read_bytes() == b'read only\n'
        return result.stderr

    def upload(key, blob, directory=cache):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(10)
            client.connect(str(directory / 'socket'))
            client.sendall(b'P' + key.encode() + len(blob).to_bytes(4, 'little') + blob)
            return client.recv(1)

    def signed(key, name, data=b''):
        """A result that the trusted key signed for `key`, holding one file called `name`."""
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w', format=tarfile.USTAR_FORMAT) as tar:
            member = tarfile.TarInfo(name)
            member.size = len(data)
            tar.addfile(member, io.BytesIO(data))
        pem = project / 'test-key.pem'
        der = bytes.fromhex('302e020100300506032b657004220420') + seed
        pem.write_text('-----BEGIN PRIVATE KEY-----\n' + base64.b64encode(der).decode() + '\n-----END PRIVATE KEY-----\n')
        digest = project / 'digest'
        digest.write_bytes(hashlib.sha256(b'six:cache:v1:' + key.encode() + archive.getvalue()).digest())
        sign = ['openssl', 'pkeyutl', '-sign', '-inkey', pem, '-rawin', '-in', digest]
        return subprocess.run(sign, check=True, capture_output=True).stdout + archive.getvalue()

    server = subprocess.Popen([root / '.six/six', 'cache'], cwd=project, env=env)
    try:
        deadline = time.monotonic() + 5
        while not (cache / 'socket').is_socket():
            assert server.poll() is None and time.monotonic() < deadline
            time.sleep(0.01)
        env['SIX_CACHE_SIGNING_KEY'] = str(test_seed)
        fresh('publish', 2)
        del env['SIX_CACHE_SIGNING_KEY']
        assert {p.name for p in cache.iterdir() if len(p.name) == 64} == set(keys[0])
        fresh('reuse', 0)

        # The server keeps only what the key signed for that action, and keeps the first.
        tree, message = (cache / key for key in keys[0])
        published = tree.read_bytes()
        unused = '0' * 64
        assert upload(unused, published) == b'' and upload(unused, b'x' * 100) == b''
        assert upload(keys[0][0], signed(keys[0][0], 'other')) == b'\x01'
        assert tree.read_bytes() == published and not (cache / unused).exists()

        # A result of several pieces is stored and sent whole, and repaired once it no longer verifies.
        long = '1' * 64
        blob = signed(long, 'long', os.urandom(2 * 65536 + 1))
        assert upload(long, blob) == b'\x01' and (cache / long).read_bytes() == blob
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(10)
            client.connect(str(cache / 'socket'))
            client.sendall(b'G' + long.encode())
            sent = b''.join(iter(lambda: client.recv(1 << 16), b''))
            assert sent == len(blob).to_bytes(4, 'little') + blob
        (cache / long).write_bytes(blob[:-1] + bytes([blob[-1] ^ 1]))
        assert upload(long, blob) == b'\x01' and (cache / long).read_bytes() == blob
        (cache / long).unlink()

        # Connections that say nothing do not hold up one that asks.
        idle = [socket.socket(socket.AF_UNIX) for _ in range(3)]
        for client in idle:
            client.connect(str(cache / 'socket'))
        start = time.monotonic()
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(10)
            client.connect(str(cache / 'socket'))
            client.sendall(b'G' + keys[0][1].encode())
            assert int.from_bytes(client.recv(4, socket.MSG_WAITALL), 'little') == len(message.read_bytes())
        assert time.monotonic() - start < 1
        for client in idle:
            client.close()

        # Whoever can write the directory still cannot make a client accept anything else.
        tree.write_bytes(message.read_bytes())
        fresh('substituted', 1)
        # An entry that could never be served gives way to a result that verifies.
        assert upload(keys[0][0], published) == b'\x01' and tree.read_bytes() == published
        fresh('repaired', 0)
        tree.unlink()
        assert upload(keys[0][0], signed(keys[0][0], 'other')) == b'\x01'
        fresh('without-output', 1)
        message.write_bytes(message.read_bytes()[:-1])
        fresh('damaged', 2)
    finally:
        server.terminate()
        server.wait(timeout=5)
    fresh('offline', 2)

    # A server short of file descriptors keeps serving, and keeps the first result.
    crowded = project / 'crowded'
    crowded.mkdir()
    limit = 40
    server = subprocess.Popen([root / '.six/six', 'cache'], cwd=project, env=dict(env, SIX_CACHE=str(crowded)),
                              preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (limit, limit)))
    try:
        while not (crowded / 'socket').is_socket():
            assert server.poll() is None
            time.sleep(0.01)
        key = 'a' * 64
        first, second = signed(key, 'first'), signed(key, 'second')
        entry = crowded / key
        assert upload(key, first, crowded) == b'\x01' and upload(key, second, crowded) == b'\x01' and entry.read_bytes() == first
        idle = []
        for _ in range(3 * limit):
            client = socket.socket(socket.AF_UNIX)
            client.setblocking(False)
            try:
                client.connect(str(crowded / 'socket'))
            except BlockingIOError:
                pass
            idle.append(client)
        time.sleep(0.5)
        for client in idle:
            client.close()
        time.sleep(0.3)
        assert server.poll() is None and upload(key, second, crowded) == b'\x01' and entry.read_bytes() == first
        # With every number of descriptors left, a second result never takes the place of the first.
        for spare in range(6):
            idle = []
            while len(os.listdir(f'/proc/{server.pid}/fd')) < limit - 1 - spare:
                client = socket.socket(socket.AF_UNIX)
                client.connect(str(crowded / 'socket'))
                idle.append(client)
                time.sleep(0.01)
            try:
                upload(key, second, crowded)
            except OSError:
                pass
            assert entry.read_bytes() == first, spare
            for client in idle:
                client.close()
            time.sleep(0.3)
        # Whatever is in an entry's place, clients that repair it at once leave one valid result.
        def unreadable():
            entry.write_bytes(first)
            entry.chmod(0)

        for damage in (lambda: entry.write_bytes(b'x' * 200), lambda: (entry / 'sub').mkdir(parents=True), lambda: os.mkfifo(entry), unreadable):
            entry.unlink()
            damage()
            clients = [threading.Thread(target=upload, args=(key, blob, crowded)) for blob in [first, second] * 6]
            for client in clients:
                client.start()
            for client in clients:
                client.join()
            assert entry.is_file() and entry.read_bytes() in (first, second)
            assert {p.name for p in crowded.iterdir()} - {'lock'} == {key, 'socket'}
    finally:
        server.terminate()
        server.wait(timeout=5)

    # A server that accepts connections and never answers costs time, not the build.
    silent = project / 'silent'
    silent.mkdir()
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(silent / 'socket'))
        listener.listen()
        # The first step waits once; the driver then leaves the cache out of the rest.
        start = time.monotonic()
        assert 'did not answer in time' in fresh('stalled', 2, silent)
        assert 5 < time.monotonic() - start < 12

    # Nor does one that announces a result and sends none of it, however long the result it announces.
    announcing = project / 'announcing'
    announcing.mkdir()
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(announcing / 'socket'))
        listener.listen()
        held = []

        def announce():
            while True:
                try:
                    client, _ = listener.accept()
                except OSError:
                    return
                held.append(client)
                client.recv(65, socket.MSG_WAITALL)
                client.sendall((1 << 30).to_bytes(4, 'little') + bytes(64))

        threading.Thread(target=announce, daemon=True).start()
        start = time.monotonic()
        assert 'did not answer in time' in fresh('announced', 2, announcing)
        assert 5 < time.monotonic() - start < 12 and len(held) == 1
