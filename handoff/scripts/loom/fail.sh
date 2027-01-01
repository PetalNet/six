#!/bin/bash
# Deliberate failures in the Loom trial project: each must fail the build. Results go to /tmp/fail.log.
cd "$(dirname "$0")"
trial() {
    cp "$2" /tmp/fail.orig
    python3 - "$2" "$3" <<'PY'
import sys
path, kind = sys.argv[1:]
s = open(path).read()
if kind == 'format':
    assert 'use std::' in s
    s = s.replace('use std::', 'use   std::', 1)
elif kind == 'clippy':
    s = s.replace('fn main() {\n', 'fn main() {\n    let deliberate = [1u8];\n    if deliberate.len() == 0 {\n        return;\n    }\n', 1)
else:
    s = s.replace('    #[test]\n', '    #[test]\n    fn deliberate_failure() {\n        panic!("deliberate failure");\n    }\n\n    #[test]\n', 1)
open(path, 'w').write(s)
PY
    bash loom.sh
    echo "== $1: $(tail -1 /tmp/loom-roc.log)"
    grep -a -E "^error|deliberate|Diff in|^test result|len_zero|panicked" /tmp/loom-roc.log | head -8
    cp /tmp/fail.orig "$2"
}
{
    trial format proj/core/rust/src/api/loom.rs format
    trial clippy proj/preview/src/main.rs clippy
    trial test proj/preview/src/main.rs test
    bash loom.sh; echo "== restored: $(tail -2 /tmp/loom-roc.log | tr '\n' ' ')"
    echo finished
} > /tmp/fail.log 2>&1
