#!/usr/bin/env bash
# Assemble each toolchain once, with its lock digest as the directory name.
set -euo pipefail
cd "$(dirname "$0")"
locks=$PWD
if [[ ${1:-} == --wsl ]]; then
  shift
  mkdir -p "$HOME/.cache/six"
  cd "$HOME/.cache/six"
fi
mkdir -p .out/toolchains
exec 9>.out/provision.lock
flock 9

assemble() (
  staging=$(mktemp -d .out/toolchains/.stage.XXXXXX)
  trap 'rm -rf "$staging"' EXIT
  cp "$locks/$1" "$staging/lock"
  base=".out/toolchains/$(sha256sum "$staging/lock" | cut -d ' ' -f 1)"
  [[ ! -f "$base/.complete" ]] || exit 0
  root=$(realpath "$staging/root")
  mkdir -p "$root"/{proc,dev,tmp}
  while read -r checksum url || [[ -n $checksum ]]; do
    [[ $checksum =~ ^[0-9a-f]{64}$ && $url == https://* ]] || exit 1
    archive="$staging/${url##*/}"
    curl --compressed --retry 3 --proto '=https' -fsSL "$url" -o "$archive"
    echo "$checksum  $archive" | sha256sum -c
    case "${url##*/}" in
      zig-*.tar.xz|roc-*.tar.gz)
        tar -xf "$archive" -C "$root" --strip-components=1 ;;
      *.tar.zst)
        tar --zstd -xf "$archive" -C "$root" targets/x64musl/{rcrt1.o,libc.a} ;;
      ZigGlue.roc) cp "$archive" "$root/" ;;
      *.apk) tar --warning=no-unknown-keyword -xf "$archive" -C "$root" --exclude='.SIGN*' --exclude='.PKGINFO' ;;
      *.tar.xz)
        tar -xJf "$archive" -C "$staging"
        component="${archive##*/}"
        component="${component%.tar.xz}"
        (cd "$staging/$component" && ./install.sh --destdir="$root" --prefix=/usr/local --disable-ldconfig >/dev/null)
        rm -rf "$staging/$component" ;;
      *) echo "unsupported toolchain archive: $archive" >&2; exit 1 ;;
    esac
    rm "$archive"
  done < "$staging/lock"
  cmp "$locks/$1" "$staging/lock"
  touch "$staging/.complete"
  mv -T "$staging" "$base"
)

arch=${1:-$(uname -m)}
case $arch in
  x86_64)
    assemble bootstrap.lock
    assemble toolchain.lock ;;
  aarch64|riscv64) assemble "bootstrap-$arch.lock" ;;
  *) echo 'Unsupported Linux host architecture' >&2; exit 1 ;;
esac
