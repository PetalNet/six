#!/bin/bash
# cmp.sh CMD...: runs real Cargo in the sandbox on the probe workspace, with crates.io replaced by the vendored copies.
here=$(cd "$(dirname "$0")" && pwd)
exec "$here/cbox.sh" "${WS:-$here/ws}" /bin/sh -c '
mkdir -p /tmp/cargo /tmp/v; printf "[source.crates-io]\nreplace-with = \"vendored\"\n[source.vendored]\ndirectory = \"/tmp/v\"\n" > /tmp/cargo/config.toml
for name in cfg-if-1.0.5 libc-0.2.192; do [ -d /crates/$name ] && { mkdir /tmp/v/$name; ln -s /crates/$name/* /tmp/v/$name/; echo "{\"files\":{},\"package\":\"$(grep -A3 "^name = \"${name%-*}\"" /src/Cargo.lock | grep checksum | cut -d\" -f2)\"}" > /tmp/v/$name/.cargo-checksum.json; }; done
"$@"' sh "$@"
