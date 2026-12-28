#!/usr/bin/env bash
# Run with Zig 0.17.1 and Roc 0.1.0 on PATH.
set -euo pipefail
mkdir -p .six
arch=$(uname -m)
case "$arch" in
    x86_64) target=x64musl ;;
    aarch64) target=arm64musl ;;
    *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac
fetch() {
    if [[ ! -f .six/$1 ]] || ! echo "$2  .six/$1" | sha256sum --status -c -; then
        curl -fsSL "$3" -o ".six/$1.part"
        echo "$2  .six/$1.part" | sha256sum -c -
        mv ".six/$1.part" ".six/$1"
    fi
}
fetch ZigGlue.roc 1863ef8ed10f4222f8ca4147fe8548c69cdb6618e380f7029df235704c1ca33b https://raw.githubusercontent.com/roc-lang/roc/0.1.0/src/glue/src/ZigGlue.roc
fetch linker.tar.zst d0f6ad103f5dfefb455655a31074d95182bd4074884dd70c568670c1f9813237 https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.2.0/4TBg4QevEDehH29pkJ1ajYPUjJpwHifCkAXkqAdJ2SXL.tar.zst
tar xf .six/linker.tar.zst -C runtime targets/"$target"/{rcrt1.o,libc.a,libzigc.a}
roc glue .six/ZigGlue.roc .six runtime/main.roc
zig build-obj host.zig -target "$arch-linux-musl" -mcpu=baseline -O ReleaseSafe -fstrip -fPIC -fcompiler-rt -lc -femit-bin=.six/host.o
zig ar rcsD runtime/targets/"$target"/libhost.a .six/host.o
roc test driver/Scheduler.roc
roc build driver/main.roc --opt=speed --output=.six/six
zig build-exe platform.zig -mcpu=baseline -O ReleaseSafe -fstrip -femit-bin=.six/worker
