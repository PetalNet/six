#!/bin/bash
# Build the Loom trial project with the Six binaries in ../loomsix; the log goes to /tmp/loom-roc.log.
cd "$(dirname "$0")/proj"
ulimit -n 65536 2>/dev/null
start=$(date +%s.%N)
HOME=$PWD/../home ../../loomsix/six build "$@" > /tmp/loom-roc.log 2>&1
echo "exit $? after $(echo "$(date +%s.%N) - $start" | bc)s" >> /tmp/loom-roc.log
