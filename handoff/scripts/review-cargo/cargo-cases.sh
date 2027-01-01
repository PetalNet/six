#!/bin/bash
# Real Cargo on this round's probe packages.
here=$(cd "$(dirname "$0")" && pwd); cd "$here"
./rc.sh sharedinc cargo test --tests -p sharedinc --offline --locked
./rc.sh sibinc cargo test --tests -p sibinc --offline --locked
./rc.sh nonl cargo test --tests -p nonl --offline --locked
./rc.sh benchplain-clippy cargo clippy --all-targets -p benchplain --offline --locked -- -D warnings
./rc.sh vuser-test cargo test --tests -p vuser --offline --locked
./rc.sh vuser-clippy cargo clippy --all-targets -p vuser --offline --locked -- -D warnings
./rc.sh badkey cargo test --tests -p badkey --offline --locked
./rc.sh metadata-release cargo metadata --format-version 1 --release --offline --locked
./rc.sh ltomix cargo test --tests -p ltomix --offline --locked
echo done
