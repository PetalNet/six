#!/bin/bash
# The root-package project under Six, each check beside how real Cargo ended (single-cargo.sh).
here=$(cd "$(dirname "$0")" && pwd); L=$here/logs
run() { name=$1 want=$2; shift 2
  list=$(printf '\t\t\t%s,\n' "$@")
  python3 - "$here/single/plan.roc" "$list" <<'P'
import re,sys
path,checks=sys.argv[1:]; text=open(path).read()
open(path,'w').write(re.sub(r'checks: \[\n.*?\n\t\t\],', lambda m: 'checks: [\n'+checks+'\n\t\t],', text, flags=re.S))
P
  WSDIR=single "$here/six.sh" "$L/$name.log"
  code=$(sed -n 's/^exit \([0-9]*\) after.*/\1/p' "$L/$name.log" | tail -1)
  [ "$code" = 0 ] && got=pass || got=fail; [ "$got" = "$want" ] && mark=ok || mark=WRONG
  echo "$mark $name: $got (Cargo: $want); $(tail -2 "$L/$name.log" | head -1 | cut -c1-90)"; }
run single-fmt pass 'Format("f", "single")'
run single-clippy pass 'Clippy("c", "single")'
run single-test pass 'Test("t", "single", 2)'
run single-cov pass 'Coverage("v", "single", 2)'
run sub pass 'Test("t", "sub", 2)' 'Format("f", "sub")' 'Clippy("c", "sub")'
echo done
