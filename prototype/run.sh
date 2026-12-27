#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash provision.sh
mkdir -p .out
toolchains="${XDG_CACHE_HOME:-$HOME/.cache}/six/.out/toolchains"

# The executor is one static binary that provisions its own
# toolchains, so it can be copied onto PATH.
install_six() {
  install -D -m 755 .out/six "${1:-$HOME/.local/bin}/six"
  echo "Installed ${1:-$HOME/.local/bin}/six"
}

# This checkout's own plan builds on x86-64 only. On ARM64 the native tools
# build the executor, which embeds the host library for Roc plans.
if [[ $(uname -m) == aarch64 ]]; then
  [[ ${1:-} == install ]] || { echo 'This checkout builds only its executor on ARM64. Run bash run.sh install, then six build in your repository.' >&2; exit 1; }
  tools="$toolchains/$(sha256sum bootstrap-aarch64.lock | cut -d ' ' -f 1)-2/root"
  flags=(-target aarch64-linux-musl -O ReleaseSafe -fstrip)
  "$tools/roc" glue "$tools/ZigGlue.roc" .out platform/main.roc
  mkdir -p platform/targets/arm64musl
  "$tools/zig" build-lib host.zig "${flags[@]}" -fPIC -fcompiler-rt -femit-bin=platform/targets/arm64musl/libhost.a
  "$tools/zig" build-exe executor.zig "${flags[@]}" -femit-bin=.out/six
  install_six "${@:2}"
  exit
fi

fingerprint() {
  sha256sum *.zig platform/*.{roc,zig} bootstrap*.lock toolchain.lock windows-*.lock node*.lock run.sh provision.sh | sha256sum
}

link_receipt() {
  sha256sum bootstrap.lock platform/targets/{x64musl,x64v1musl}/{rcrt1.o,libc.a,libhost.a} >.out/link.sha256
}

# Stage zero breaks the cycle. Keep its host archive and store separate from
# the workspace that runs the sandbox-built executor.
bootstrap() (
  exec 9>.out/executor.lock
  flock -n 9 || { echo 'Stop the server or finish the active build before bootstrapping.' >&2; exit 1; }
  seed=$(mktemp -d .out/seed.XXXXXX)
  trap 'rm -rf "$seed"' EXIT
  mkdir -p "$seed"/{.out,cache/six/.out,platform/targets/{x64musl,x64v1musl}}
  ln -s "$toolchains" "$seed/cache/six/.out/toolchains"
  cp *.zig plan.roc Packages.roc bootstrap*.lock toolchain.lock windows-*.lock node*.lock run.sh provision.sh "$seed/"
  cp platform/*.{roc,zig} "$seed/platform/"
  tools="$toolchains/$(sha256sum "$seed/bootstrap.lock" | cut -d ' ' -f 1)-2/root"
  (
    cd "$seed"
    [[ $(fingerprint) == "$digest" ]]
    "$tools/roc" glue "$tools/ZigGlue.roc" .out platform/main.roc
    flags=(-target x86_64-linux-musl -mcpu=baseline -O ReleaseSafe -fstrip)
    "$tools/zig" build-lib host.zig "${flags[@]}" -fPIC -fcompiler-rt -femit-bin=.out/libhost.a
    for target in platform/targets/*; do
      cp "$tools"/targets/x64musl/{rcrt1.o,libc.a} .out/libhost.a "$target/"
    done
    "$tools/zig" build-exe executor.zig "${flags[@]}" -femit-bin=.out/seed
    link_receipt
    XDG_CACHE_HOME=$PWD/cache .out/seed build self --no-link
  )

  # A fresh store has exactly one output with each of these names. A missing
  # or ambiguous output fails installation rather than picking an old artifact.
  for name in six six-configure libhost.a host.o roc_platform_abi.zig; do
    cp -T "$seed"/cache/six/store/*/"$name" "$seed/$name"
  done
  (cd "$seed" && sha256sum six six-configure libhost.a host.o roc_platform_abi.zig) >"$seed/stage1.sha256"
  "$seed/six-configure" "$seed/plan.json"
  "$seed/.out/six-configure" "$seed/seed.json"
  cmp "$seed/seed.json" "$seed/plan.json"
  for arch in x64musl x64v1musl; do
    cp "$seed/libhost.a" "$seed/platform/targets/$arch/"
  done
  (cd "$seed" && link_receipt)
  [[ $(fingerprint) == "$digest" ]] && cmp plan.roc "$seed/plan.roc" && cmp Packages.roc "$seed/Packages.roc" || {
    echo 'Sources changed during bootstrap. Run again.' >&2; exit 1;
  }
  # Direct builds also require the receipt. Publish it last under the lock.
  rm -f .out/link.sha256 .out/bootstrap.sha256
  if [[ -d platform/targets ]]; then mv platform/targets "$seed/old-targets"; fi
  mv "$seed/platform/targets" platform/targets
  ln -sfn "$tools/roc" .out/roc
  ln -sfn "$tools/zig" .out/zig
  mv -f "$seed/roc_platform_abi.zig" .out/
  mv -f "$seed/stage1.sha256" .out/
  mv -f "$seed/six" .out/six
  echo "$digest" >.out/bootstrap.sha256
  mv "$seed/.out/link.sha256" .out/
)

digest=$(fingerprint)
if [[ ! -x .out/six || ! -x .out/roc || ! -x .out/zig || ! -f .out/link.sha256 ||
      $(cat .out/bootstrap.sha256 2>/dev/null || :) != "$digest" ]] ||
   ! sha256sum --status -c .out/link.sha256; then
  bootstrap
fi
if [[ ${1:-} == install ]]; then install_six "${@:2}"; exit; fi
exec .out/six build "$@"
