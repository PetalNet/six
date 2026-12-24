#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
for script in ../.agents/setup *.sh; do bash -n "$script"; done
bash run.sh runtime
# Tests run Node and busybox sh from node.lock and node-glibc.lock.
bash provision.sh node.lock node-glibc.lock
.out/zig fmt --check *.zig platform/*.zig
.out/roc fmt --check plan.roc Packages.roc platform/*.roc
.out/roc check plan.roc
.out/roc test platform/PubGrub.roc
python3 test_cli.py

install=$(mktemp -d .out/native.XXXXXX)
trap 'rm -rf "$install"' EXIT
cargo install --path demo --root "$install" --offline --locked --target-dir "$install/target"
[[ $("$install/bin/six-demo") == 'HELLO FROM A DECLARED SOURCE INPUT' ]]
