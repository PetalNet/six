#!/bin/bash
# Runs real Cargo (with clippy and rustfmt) on a copy of the probe workspace in a sandbox laid out like a Rust step.
# usage: cbox.sh PROJECT CMD...   The project is mounted read-only at /src; crates.io crates come from ../rs/vendor.
here=$(cd "$(dirname "$0")" && pwd); RS=$here/../rs; S=$RS/store
k() { python3 -c "import json,sys;print(json.load(open('$RS/keys.json'))[sys.argv[1]])" "$1"; }
T=x86_64-unknown-linux-gnu; M=x86_64-linux-gnu
proj=$1; shift
exec bwrap --die-with-parent --unshare-all --clearenv --hostname six --uid 0 --gid 0 \
  --proc /proc --dev /dev --tmpfs /tmp --dir /tmp/work --chdir /src \
  --ro-bind "$proj" /src --ro-bind "$RS/vendor" /crates \
  --ro-bind $S/$(k rustc)/source/rustc /rust \
  --ro-bind $S/$(k rust-std)/source/rust-std-$T/lib/rustlib/$T/lib /std/lib/rustlib/$T/lib \
  --ro-bind $S/$(k cargo)/source/cargo/bin/cargo /bin/cargo \
  --ro-bind $S/$(k clippy)/source/clippy-preview/bin/cargo-clippy /bin/cargo-clippy \
  --ro-bind $S/$(k clippy)/source/clippy-preview/bin/clippy-driver /bin/clippy-driver \
  --ro-bind $S/$(k rustfmt)/source/rustfmt-preview/bin/cargo-fmt /bin/cargo-fmt \
  --ro-bind $S/$(k rustfmt)/source/rustfmt-preview/bin/rustfmt /bin/rustfmt \
  --ro-bind $S/$(k libc6)/source/usr/lib/$M /lib/$M \
  --ro-bind $S/$(k libc6)/source/usr/lib/$M/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2 \
  --ro-bind $S/$(k libc6-dev)/source/usr/lib/$M /usr/lib/$M \
  --ro-bind $S/$(k libgcc-s1)/source/usr/lib/$M/libgcc_s.so.1 /lib/gcc/libgcc_s.so.1 \
  --ro-bind $S/$(k libgcc-s1)/source/usr/lib/$M/libgcc_s.so.1 /lib/gcc/libgcc_s.so \
  --ro-bind $S/$(k zlib1g)/source/usr/lib/$M /lib/z \
  --ro-bind $S/$(k busybox-static)/source/usr/bin/busybox /bin/sh \
  --ro-bind "$here/cc-lld" /bin/cc --ro-bind "$RS/jq/jq-amd64" /bin/jq --ro-bind "$here/pkg/cargo/tools" /tools --bind "$here/argdiff/out" /argout \
  --setenv LD_LIBRARY_PATH /lib/gcc:/lib/z:/rust/lib --setenv PATH /bin:/rust/bin --setenv HOME /tmp \
  --setenv CARGO_TARGET_DIR /tmp/target --setenv CARGO_HOME /tmp/cargo --setenv RUSTC /rust/bin/rustc --setenv RUSTFLAGS "--sysroot /std" --setenv SYSROOT /std \
  -- "$@"
