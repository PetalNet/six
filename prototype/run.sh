#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash provision.sh

# The package executor is one static binary that provisions its own
# toolchains, so it can be copied onto PATH.
install_six() {
  install -D -m 755 .out/six "${1:-$HOME/.local/bin}/six"
  echo "Installed ${1:-$HOME/.local/bin}/six"
}

# This checkout's own plan builds on x86-64 only. Elsewhere the native tools
# build the executor, which on ARM64 embeds the host library for Roc plans.
arch=$(uname -m)
if [[ $arch != x86_64 ]]; then
  if [[ $# == 0 ]]; then set -- package; fi
  [[ $1 == package || $1 == install ]] || { echo 'This checkout builds only its executor on this host. Run bash run.sh install, then six build in your workspace.' >&2; exit 1; }
  tools=".out/toolchains/$(sha256sum "bootstrap-$arch.lock" | cut -d ' ' -f 1)/root"
  flags=(-target "$arch-linux-musl" -O ReleaseSafe -fstrip)
  if [[ $arch == aarch64 ]]; then
    "$tools/roc" glue "$tools/ZigGlue.roc" .out platform/main.roc
    mkdir -p platform/targets/arm64musl
    "$tools/zig" build-lib host.zig "${flags[@]}" -fPIC -fcompiler-rt -femit-bin=platform/targets/arm64musl/libhost.a
  fi
  "$tools/zig" build-exe executor.zig "${flags[@]}" -femit-bin=.out/six
  if [[ $1 == install ]]; then install_six "${@:2}"; exit; fi
  exec .out/six "$@"
fi

fingerprint() {
  sha256sum *.zig platform/*.roc bootstrap*.lock toolchain.lock windows-*.lock node*.lock run.sh provision.sh | sha256sum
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
  mkdir -p "$seed"/{.out,platform/targets/{x64musl,x64v1musl}}
  cp *.zig plan.roc bootstrap*.lock toolchain.lock windows-*.lock node*.lock run.sh provision.sh "$seed/"
  cp platform/*.roc "$seed/platform/"
  lock=$(sha256sum "$seed/bootstrap.lock" | cut -d ' ' -f 1)
  tools="$PWD/.out/toolchains/$lock/root"
  ln -s "$PWD/.out/toolchains" "$seed/.out/toolchains"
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
    .out/seed build self
  )

  # A fresh store has exactly one producer for each of these names. A missing
  # or ambiguous output fails installation rather than picking an old artifact.
  for name in six six-configure libhost.a host.o roc_platform_abi.zig; do
    cp -T "$seed"/.out/store/*/"$name" "$seed/$name"
  done
  (cd "$seed" && sha256sum six six-configure libhost.a host.o roc_platform_abi.zig) >"$seed/stage1.sha256"
  "$seed/six-configure" --plan-fd 3 3>"$seed/plan.json"
  "$seed/.out/six-configure" --plan-fd 3 3>"$seed/seed.json"
  cmp "$seed/seed.json" "$seed/plan.json"
  for arch in x64musl x64v1musl; do
    cp "$seed/libhost.a" "$seed/platform/targets/$arch/"
  done
  (cd "$seed" && link_receipt)
  [[ $(fingerprint) == "$digest" ]] && cmp plan.roc "$seed/plan.roc" || {
    echo 'Sources changed during bootstrap. Run again.' >&2; exit 1;
  }
  # Direct builds also require the receipt. Publish it last under the lock.
  rm -f .out/link.sha256 .out/bootstrap.sha256
  if [[ -d platform/targets ]]; then mv platform/targets "$seed/old-targets"; fi
  mv "$seed/platform/targets" platform/targets
  ln -sfn "toolchains/$lock/root/roc" .out/roc
  ln -sfn "toolchains/$lock/root/zig" .out/zig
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
if [[ ${1:-} == package ]]; then exec .out/six "$@"; fi
exec .out/six build "$@"
