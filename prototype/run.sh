#!/usr/bin/env bash
# Throwaway spike: compile Roc plan, hand its JSON to the Zig graph runner.
set -euo pipefail
cd "$(dirname "$0")"

if [[ ! -f .platform/main.roc ]]; then
  mkdir -p .platform
  curl -fL 'https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.0.0/AnZoxzoGPtSGQ15EQh6pBeeaHJ7aizP9MQhK81dES3Uq.tar.zst' -o .platform/platform.tar.zst
  tar --zstd -xf .platform/platform.tar.zst -C .platform
fi

mkdir -p .out
image=$(cat toolchain.lock)
digest=${image##*@sha256:}
base=".out/toolchains/$digest"
if [[ ! -f "$base/.complete" ]]; then
  mkdir -p "$base"
  skopeo copy --override-os linux --override-arch amd64 \
    "docker://$image" "oci:$base/oci:rust"
  if [[ -d "$base/bundle" ]]; then rm -rf "$base/bundle"; fi
  umoci unpack --rootless --image "$base/oci:rust" "$base/bundle"
  touch "$base/.complete"
fi
roc build plan.roc --output=.out/plan
zig build-exe engine.zig -O ReleaseSafe -femit-bin=.out/engine
.out/plan > .out/plan.json
.out/engine .out/plan.json "$@"
