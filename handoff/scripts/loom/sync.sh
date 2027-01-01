#!/bin/bash
# Copy the working Six runtime and the Cargo package into the Loom trial project and build the library program.
set -e
cd "$(dirname "$0")"
export TMPDIR=$PWD/.. PATH=$PWD/../sdk:$PATH
repo=$PWD/../../../..
rm -rf proj/runtime proj/cargo
cp -a "$repo/runtime" proj/runtime
mkdir proj/cargo
cp ../sixpkgs/cargo/*.roc proj/cargo/
# Neither platform is published yet, so both headers point at the working tree's copy.
sed -i 's|platform "https://[^"]*"|platform "../runtime/main.roc"|' proj/cargo/package.roc
sed -i 's|platform "https://[^"]*"|platform "../runtime/library.roc"|' proj/cargo/library.roc
(cd proj/cargo && roc build library.roc --opt=speed --output=../cargo-library)
