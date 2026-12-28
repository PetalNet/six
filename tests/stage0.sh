#!/usr/bin/env bash
# Linux x86-64 with IA32 support, Zig 0.17.1, bubblewrap, Python, strace and gh.
set -euo pipefail
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
zig test platform.zig
zig build-exe platform.zig -femit-bin="$scratch/worker"
gh release download 0.1.2 -R PetalNet/six -p six-x86_64-linux -O "$scratch/six"
echo "25a6abcdce24b2614042ab899f05376c1e8b8dce7d2e1feb1f493fa852a7c671  $scratch/six" | sha256sum -c -
chmod +x "$scratch/six"

# Only the reference process sees the Guix checkout. Its empty toolchain
# needs mount points for bubblewrap, which the release cannot provision.
guix=f69431e09660654f2499be0c5aa36356f8f199a4
git cat-file -e "$guix" || git fetch --quiet origin "$guix"
git archive "$guix" prototype/examples/bootstrap | tar -x -C "$scratch" --strip-components=2
(
    cd "$scratch/bootstrap"
    sed -i '/^import /{ /import Stage0\|import pf.Plan/!d; };s/Stage0.builds.concat.*/Stage0.builds }/' plan.roc
    sed -i 's/Build.no_toolchain/"\\n"/g' Stage0.roc
    export XDG_CACHE_HOME="$scratch/cache"
    empty="$XDG_CACHE_HOME/six/.out/toolchains/$(echo | sha256sum | cut -d' ' -f1)-2"
    mkdir -p "$empty"/root/{proc,tmp,dev}
    echo > "$empty/lock"
    touch "$empty/.complete"
    ../six build --json > ../events
)
python3 tests/stage0.py "$scratch/worker" "$scratch/bootstrap" "$scratch/events" "$scratch/store"
