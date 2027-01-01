#!/bin/bash
# six.sh LOG: builds the probe workspace with a copy of the Six binaries (bin/, from 4832ea4), its cache in review10/home.
here=$(cd "$(dirname "$0")" && pwd); cd "$here/${WSDIR:-ws}"
ulimit -n 65536 2>/dev/null
start=$(date +%s)
HOME=$here/home nice -n 10 "$here/bin/six" build > "$1" 2>&1
echo "exit $? after $(( $(date +%s) - start ))s" >> "$1"
