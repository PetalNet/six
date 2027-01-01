#!/bin/bash
# Copies the runtime and the Cargo package as reviewed (pkg/, sixpkgs at 68da0f1) into ws/ and builds the library program.
set -e
here=$(cd "$(dirname "$0")" && pwd)
export TMPDIR=$here/.. PATH=$here/../sdk:$PATH
mkdir -p "$here/ws"; cd "$here/ws"
rm -rf runtime cargo
cp -a "$here/pkg/runtime" runtime
mkdir cargo
cp "$here"/pkg/cargo/*.roc cargo/
sed -i 's|platform "https://[^"]*"|platform "../runtime/main.roc"|' cargo/package.roc
sed -i 's|platform "https://[^"]*"|platform "../runtime/library.roc"|' cargo/library.roc
if [ -x "$here/cargo-library" ]; then cp "$here/cargo-library" cargo-library; else
  (cd cargo && nice -n 10 roc build library.roc --opt=speed --output=../cargo-library) && cp cargo-library "$here/cargo-library"; fi
