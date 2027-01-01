#!/bin/bash
# Run Loom's CI plan once with stock Six 0.1.2 and keep the service alive afterwards.
cd "$(dirname "$0")/loom" || exit 1
export TMPDIR=$PWD/..
# A supervised service starts with a soft limit of 1024 open files, which the 690 parallel tests exhaust.
ulimit -n 524288
if [[ ! -e /tmp/loom-old3.exit ]]; then
    start=$(date +%s)
    ../six ci pull_request --json >/tmp/loom-old3.jsonl 2>/tmp/loom-old3.err
    echo "$? $(( $(date +%s) - start ))s" >/tmp/loom-old3.exit
fi
exec sleep infinity
