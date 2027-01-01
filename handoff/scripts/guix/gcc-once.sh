#!/bin/bash
# gcc-once.sh copy|overlay: one full build of the Guix chain through GCC with
# Six from step4-final, its log kept under gcc-logs/. It never starts again by
# itself: a failed build leaves its log and its unfinished root to look at.
mode=$1
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/sixpkgs" || exit 1
export HOME=$here/gcc-$mode
[ "$mode" = copy ] && export SIX_COPY_ROOT=1
log=$here/gcc-logs/$mode-$(date -u +%m%dT%H%M).log
../step4-final/six build > "$log" 2>&1
echo "exit $? at $(date -u +%FT%TZ)" >> "$log"
exec sleep infinity
