#!/usr/bin/env bash
# Throwaway spike: compile Roc plan, hand its JSON to the Zig graph runner.
set -euo pipefail
cd "$(dirname "$0")"

if [[ ! -f .platform/main.roc ]]; then
  mkdir -p .platform
  curl -fL 'https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.0.0/AnZoxzoGPtSGQ15EQh6pBeeaHJ7aizP9MQhK81dES3Uq.tar.zst' -o .platform/platform.tar.zst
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
roc build plan.roc --output=.out/plan
zig build-exe engine.zig -O ReleaseSafe -femit-bin=.out/engine
.out/plan > .out/plan.json
.out/engine .out/plan.json "$@"
