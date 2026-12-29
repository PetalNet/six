#!/usr/bin/env bash
# Run with Zig 0.17.1 and Roc 0.1.0 on PATH.
# `build.sh bundle [VERSION]` builds the host for both Linux targets and the
# release bundles: the platform that plans name, and in .six/release/library
# the one that library programs name. tests/lock.py needs both hosts.
set -euo pipefail
mkdir -p .six
arches=("$(uname -m)")
if [[ ${1-} == bundle ]]; then arches=(x86_64 aarch64); fi
fetch() {
    if [[ ! -f .six/$1 ]] || ! echo "$2  .six/$1" | sha256sum --status -c -; then
        curl -fsSL "$3" -o ".six/$1.part"
        echo "$2  .six/$1.part" | sha256sum -c -
        mv ".six/$1.part" ".six/$1"
    fi
}
fetch ZigGlue.roc 1863ef8ed10f4222f8ca4147fe8548c69cdb6618e380f7029df235704c1ca33b https://raw.githubusercontent.com/roc-lang/roc/0.1.0/src/glue/src/ZigGlue.roc
fetch linker.tar.zst d0f6ad103f5dfefb455655a31074d95182bd4074884dd70c568670c1f9813237 https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.2.0/4TBg4QevEDehH29pkJ1ajYPUjJpwHifCkAXkqAdJ2SXL.tar.zst
roc glue .six/ZigGlue.roc .six runtime/main.roc
for arch in "${arches[@]}"; do
    case "$arch" in
        x86_64) target=x64musl; object=host.o ;;
        aarch64) target=arm64musl; object=arm.o ;;
        *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
    esac
    tar xf .six/linker.tar.zst -C runtime targets/"$target"/{rcrt1.o,libc.a,libzigc.a}
    zig build-obj host.zig -target "$arch-linux-musl" -mcpu=baseline -O ReleaseSafe -fstrip -fPIC -fcompiler-rt -lc -femit-bin=".six/$object"
    rm -f runtime/targets/"$target"/libhost.a
    zig ar rcsD runtime/targets/"$target"/libhost.a ".six/$object"
done
if [[ ${1-} == bundle ]]; then
    mkdir -p .six/release
    rm -f .six/release/*.tar.zst
    (cd runtime && roc bundle main.roc Build.roc Kernel.roc targets/{arm64musl,x64musl}/{libc.a,libhost.a,libzigc.a,rcrt1.o} --output-dir ../.six/release)
    printf '%s/%s\n' "${2:-0.2.0}" "$(basename .six/release/*.tar.zst)" > .six/release/six-package
    # A bundle is one platform with its main.roc, so the library platform gets its own.
    rm -rf .six/library .six/release/library
    mkdir -p .six/library .six/release/library
    cp runtime/library.roc .six/library/main.roc
    cp runtime/Kernel.roc .six/library/
    cp -r runtime/targets .six/library/
    (cd .six/library && roc bundle main.roc Kernel.roc targets/{arm64musl,x64musl}/{libc.a,libhost.a,libzigc.a,rcrt1.o} --output-dir ../release/library)
    exit 0
fi
roc test driver/Scheduler.roc
roc test driver/Lock.roc
roc build driver/main.roc --opt=speed --output=.six/six
zig build-exe platform.zig -mcpu=baseline -O ReleaseSafe -fstrip -femit-bin=.six/worker
