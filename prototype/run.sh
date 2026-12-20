#!/usr/bin/env bash
# Build the platform host and the executor, then build through the executor.
set -euo pipefail
cd "$(dirname "$0")"

if [[ ! -f .platform/targets/x64musl/libc.a ]]; then
  mkdir -p .platform
  curl -fL 'https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.0.0/AnZoxzoGPtSGQ15EQh6pBeeaHJ7aizP9MQhK81dES3Uq.tar.zst' -o .platform/platform.tar.zst
  echo 'dd5e3425fdcd60212925a3afe537cc98100f790a45d2699559992c0e56ab129a  .platform/platform.tar.zst' | sha256sum -c
  tar --zstd -xf .platform/platform.tar.zst -C .platform
fi

mkdir -p .out/toolchains
digest=$(sha256sum toolchain.lock | cut -d ' ' -f 1)
base=".out/toolchains/$digest"
if [[ ! -f "$base/.complete" ]]; then
  staging=$(mktemp -d ".out/toolchains-$digest.XXXXXX")
  trap 'rm -rf "$staging"' EXIT
  mkdir -p "$staging/root"/{proc,dev,tmp}
  while read -r checksum url; do
    archive="$staging/${url##*/}"
    curl -fL "$url" -o "$archive"
    echo "$checksum  $archive" | sha256sum -c
    case "$archive" in
      *.apk) tar --warning=no-unknown-keyword -xf "$archive" -C "$staging/root" --exclude='.SIGN*' --exclude='.PKGINFO' ;;
      *.tar.xz)
        tar -xJf "$archive" -C "$staging"
        component="${archive##*/}"
        component="${component%.tar.xz}"
        (cd "$staging/$component" && ./install.sh --destdir="$(realpath ../root)" --prefix=/usr/local --disable-ldconfig >/dev/null)
        rm -rf "$staging/$component"
        ;;
      *) echo "unsupported toolchain archive: $archive" >&2; exit 1 ;;
    esac
    rm "$archive"
  done < toolchain.lock
  touch "$staging/.complete"
  mv -T "$staging" "$base"
  trap - EXIT
fi
if [[ ! -f .out/ZigGlue.roc ]]; then
  curl -fL https://raw.githubusercontent.com/roc-lang/roc/220fd47/src/glue/src/ZigGlue.roc -o .out/ZigGlue.roc
fi
echo 'dff9d8a4ea1d11f995b3683aba9e1d6b56b81d6ed123bb225456aaf637c0dba8  .out/ZigGlue.roc' | sha256sum -c
roc glue .out/ZigGlue.roc .out platform/main.roc
mkdir -p platform/targets/{x64musl,x64v1musl}
cp .platform/targets/x64musl/{crt1.o,libc.a} platform/targets/x64musl/
zig build-lib host.zig -target x86_64-linux-musl -mcpu=baseline -O ReleaseSafe -fPIC -fcompiler-rt \
  -femit-bin=platform/targets/x64musl/libhost.a
cp platform/targets/x64musl/{crt1.o,libc.a,libhost.a} platform/targets/x64v1musl/
# The executor is a separate static process that never links the app; each
# build compiles plan.roc into .out/six-configure and runs it.
zig build-exe executor.zig -target x86_64-linux-musl -mcpu=baseline -O ReleaseSafe \
  -femit-bin=.out/six.next
mv -f .out/six.next .out/six
.out/six build "$@"
