"""Compare two Six bootstrap output trees with the pinned live-bootstrap checksums."""
import hashlib
from pathlib import Path
import sys


def verify(directory):
    packages = {p.name: p for p in directory.glob('*.tar.bz2')}
    if len(packages) != 138 or 'gcc-10.5.0_0.tar.bz2' not in packages:
        raise SystemExit(f'{directory}: incomplete bootstrap ({len(packages)} packages)')
    for name, path in sorted(packages.items()):
        with path.open('rb') as stream:
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if checksums.get(name) != digest:
            raise SystemExit(f'{path}: expected {checksums.get(name)}, got {digest}')
    return set(packages)


manifest, overlay, copy = map(Path, sys.argv[1:])
data = manifest.read_bytes()
if hashlib.sha256(data).hexdigest() != '73dadcb7dd98e1b11386ad20212db773a688ca7dd85ec424bca7f8ba4a216777':
    raise SystemExit('Expected SHA256SUMS.pkgs from live-bootstrap 390b0f2633f1fbcf0da8120fae580df6ab81e178')
checksums = {name: sha for sha, name in map(str.split, data.decode().splitlines())}
if verify(overlay) != verify(copy):
    raise SystemExit('package lists differ')
print('All 138 packages match in both roots.')
