#!/bin/bash
# checks.sh LOG CHECK...: rewrites the checks of ws/plan.roc and builds. Each CHECK is a Roc expression such as 'Clippy("clippy", "benchy")'.
here=$(cd "$(dirname "$0")" && pwd); log=$1; shift
list=$(printf '\t\t\t%s,\n' "$@")
python3 - "$here/ws/plan.roc" "$list" <<'P'
import re,sys
path,checks=sys.argv[1:]
text=open(path).read()
text=re.sub(r'checks: \[\n.*?\n\t\t\],', lambda m: 'checks: [\n'+checks+'\n\t\t],', text, flags=re.S)
open(path,'w').write(text)
P
"$here/six.sh" "$log"
grep -v 'missing `\[lints\]\|^ *[0-9]* *[|~+=]\|^help:\|^ *-->.*Cargo.toml\|^$' "$log" | tail -${TAIL:-40}
