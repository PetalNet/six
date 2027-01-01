#!/bin/bash
# rc.sh NAME CMD...: runs real Cargo 1.100.1 on the copy of the probe workspace in cws/ (through cmp.sh) and records how it ended in cargo-logs/NAME.log.
here=$(cd "$(dirname "$0")" && pwd); name=$1; shift
WS=${WS:-$here/cws} nice -n 10 timeout ${T:-170} "$here/cmp.sh" "$@" > "$here/cargo-logs/$name.log" 2>&1
code=$?
echo "cargo $name: exit $code; $(grep -E '^test result|^error(\[|:)' "$here/cargo-logs/$name.log" | grep -v 'manifest' | head -4 | tr '\n' ';' | cut -c1-300)"
