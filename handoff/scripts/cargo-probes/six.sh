#!/bin/bash
# six.sh LOG: builds the probe workspace with the Six binary in ../loomsix (read-only use), its cache in review9/home.
here=$(cd "$(dirname "$0")" && pwd); cd "$here/ws"
ulimit -n 65536 2>/dev/null
start=$(date +%s)
HOME=$here/home nice -n 10 ../../loomsix/six build > "$1" 2>&1
echo "exit $? after $(( $(date +%s) - start ))s" >> "$1"
