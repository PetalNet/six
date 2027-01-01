#!/bin/bash
# Real Cargo on the root-package project.
here=$(cd "$(dirname "$0")" && pwd); cd "$here"; export WS=$here/csingle
./rc.sh single-fmt cargo fmt --check -p single
./rc.sh single-clippy cargo clippy --all-targets -p single --offline --locked -- -D warnings
./rc.sh single-test cargo test --tests -p single --offline --locked
./rc.sh sub-test cargo test --tests -p sub --offline --locked
./rc.sh sub-fmt cargo fmt --check -p sub
