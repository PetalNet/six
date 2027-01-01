#!/bin/bash
# new-cases.sh: this round's probe packages under Six, each beside how real Cargo ended on it (cargo-cases.sh, cargo-logs/summary.out).
here=$(cd "$(dirname "$0")" && pwd); . <(sed -n '/^here=/p;/^run()/,/^}/p' "$here/cases.sh"); L=$here/logs
run sharedinc pass 'Test("t", "sharedinc", 2)'
run sibinc pass 'Test("t", "sibinc", 2)'
run nonl pass 'Test("t", "nonl", 2)'
run benchplain pass 'Clippy("c", "benchplain")'
run vuser pass 'Test("t", "vuser", 2)' 'Clippy("c", "vuser")'
run badkey fail 'Test("t", "badkey", 2)'
run ltomix pass 'Test("t", "ltomix", 2)'
run covbin pass 'Coverage("cov", "binexe", 2)'
run samejob pass 'Format("ci", "native-sys")' 'Clippy("ci", "plainlib")' 'Test("ci", "plainlib", 2)' 'Coverage("ci", "plainlib", 2)'
echo done
