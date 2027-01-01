#!/bin/bash
# collect.sh NAME PKG CONFIG...: in the sandbox, asks real Cargo 1.100.1 for the unit graph of `cargo test --no-run --tests -p PKG`
# (as tools/units.jq and metadata.jq write it) and for the commands it runs (`-v`), with the given --config values.
here=$(cd "$(dirname "$0")/.." && pwd); name=$1 pkg=$2; shift 2
cfg=; for c in "$@"; do cfg="$cfg --config '$c'"; done
mkdir -p "$here/argdiff/out/$name"
WS=$here/cws nice -n 10 "$here/jbox.sh" "$here/cws" /bin/sh -c '
mkdir -p /tmp/cargo /tmp/v; printf "[source.crates-io]\nreplace-with = \"vendored\"\n[source.vendored]\ndirectory = \"/tmp/v\"\n" > /tmp/cargo/config.toml
for n in cfg-if-1.0.5 libc-0.2.192; do mkdir /tmp/v/$n; ln -s /crates/$n/* /tmp/v/$n/; echo "{\"files\":{},\"package\":\"$(grep -A3 "^name = \"${n%-*}\"" /src/Cargo.lock | grep checksum | cut -d\" -f2)\"}" > /tmp/v/$n/.cargo-checksum.json; done
out=/argout/'"$name"'
cargo metadata --format-version 1 --locked --offline 2>/dev/null | jq -r -f /tools/metadata.jq | sed "s|/tmp/v/|/crates/|g" > $out/packages.tsv
/rust/bin/rustc --print cfg > $out/cfg
RUSTC_BOOTSTRAP=1 cargo test --no-run --tests -p '"$pkg"' --locked --offline --unit-graph -Zunstable-options '"$cfg"' 2>/dev/null | jq -r -f /tools/units.jq > $out/test-'"$pkg"'.tsv
cargo test --no-run --tests -p '"$pkg"' --locked --offline -v '"$cfg"' > $out/cargo-v.txt 2>&1
echo "exit $?" >> $out/cargo-v.txt'
tail -1 "$here/argdiff/out/$name/cargo-v.txt"
