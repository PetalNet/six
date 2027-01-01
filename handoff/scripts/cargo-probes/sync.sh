#!/bin/bash
# Copies the working Six runtime and the Cargo package into ws/ and builds the library program.
set -e
here=$(cd "$(dirname "$0")" && pwd)
export TMPDIR=$here/.. PATH=$here/../sdk:$PATH
repo=$here/../../../..
mkdir -p "$here/ws"; cd "$here/ws"
rm -rf runtime cargo
cp -a "$repo/runtime" runtime
mkdir cargo
cp ../../sixpkgs/cargo/*.roc cargo/
sed -i 's|platform "https://[^"]*"|platform "../runtime/main.roc"|' cargo/package.roc
sed -i 's|platform "https://[^"]*"|platform "../runtime/library.roc"|' cargo/library.roc
(cd cargo && roc build library.roc --opt=speed --output=../cargo-library)
