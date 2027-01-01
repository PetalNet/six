#!/bin/bash
# ask.sh KIND PKG PLANDIR [THREADS]: asks the library program directly (as ../rs/lib.py does) for the steps of one check, with the sources of ws/plan.roc.
here=$(cd "$(dirname "$0")" && pwd)
kind=$1 pkg=$2 plan=$3
src=$(python3 -c "
import re,sys
t=open(sys.argv[1]).read(); l=re.search(r'sources: \[(.*?)\]', t, re.S).group(1)
print('\\\\x1f'.join(['Cargo.toml','Cargo.lock']+re.findall(r'\"([^\"]*)\"', l)))" "${PLANROC:-$here/ws/plan.roc}")
case $kind in clippy) g=all-$pkg.tsv; tail= ;; *) g=test-$pkg.tsv; tail="\\n${4:-2}" ;; esac
python3 "$here/../rs/lib.py" "${LIB:-$here/cargo-library}" "$kind\\nx86_64\\njob\\n$pkg\\n$src$tail" "$plan/packages.tsv" "$plan/cfg" "$plan/$g"
