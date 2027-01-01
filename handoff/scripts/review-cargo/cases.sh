#!/bin/bash
# cases.sh: builds the probe workspace once for each check and prints how it ended
# beside how Cargo ends on the same package (pass or fail).
here=$(cd "$(dirname "$0")" && pwd); L=$here/logs; mkdir -p "$L"
run() { # run NAME EXPECTED CHECK...
  name=$1 want=$2; shift 2
  "$here/checks.sh" "$L/$name.log" "$@" > /dev/null 2>&1
  code=$(sed -n 's/^exit \([0-9]*\) after.*/\1/p' "$L/$name.log" | tail -1)
  if [ "$code" = 0 ]; then got=pass; else got=fail; fi
  [ "$got" = "$want" ] && mark=ok || mark=WRONG
  echo "$mark $name: $got (Cargo: $want) $(grep -c '^test .* ok$' "$L/$name.log") tests ok; $(tail -2 "$L/$name.log" | head -1 | cut -c1-80)"
}
run harnessless fail 'Test("t", "harnessless", 2)'
run lintuser fail 'Clippy("c", "lintuser")'
run buildwarn fail 'Clippy("c", "buildwarn")'
run cliptoml fail 'Clippy("c", "cliptoml")'
run fmtcfg pass 'Format("f", "fmtcfg")'
run binexe pass 'Test("t", "binexe", 2)'
run macros pass 'Test("t", "macros", 2)' 'Coverage("cov", "macros", 2)'
run filebang pass 'Test("t", "filebang", 2)'
run outdir pass 'Test("t", "outdir", 2)'
run linkargs pass 'Test("t", "linkargs", 2)' 'Test("t", "linkargs2", 2)'
run kinds pass 'Test("t", "kinds", 2)' 'Test("t", "cdy", 2)'
run envcfg pass 'Test("t", "envcfg", 2)' 'Clippy("c", "envcfg")'
run hosts pass 'Test("t", "hosts", 2)'
run scripterr fail 'Test("t", "scripterr", 2)'
run cover pass 'Coverage("cov", "lintuser", 2)' 'Coverage("cov", "plainlib", 2)'

# A crate from a source that is not supported stops the build with the library's message.
cp "$here/ws/Cargo.lock" "$L/Cargo.lock.keep"
printf '\n[[package]]\nname = "elsewhere"\nversion = "0.3.0"\nsource = "git+https://example.com/elsewhere#abc"\n' >> "$here/ws/Cargo.lock"
run gitsource fail 'Test("t", "hosts", 2)'
grep -a '^six:' "$L/gitsource.log"
cp "$L/Cargo.lock.keep" "$here/ws/Cargo.lock"

# Profiles that optimize at the link, as Cargo passes them on.
flags() { sed -i "s|flags: \[.*\],|flags: [\"--config\", \"profile.dev.debug=\\\\\"line-tables-only\\\\\"\"$1],|" "$here/ws/plan.roc"; }
flags ', "--config", "profile.dev.lto=true", "--config", "profile.dev.opt-level=1"'
run lto-fat pass 'Test("t", "binexe", 2)' 'Test("t", "kinds", 2)' 'Test("t", "macros", 2)'
flags ', "--config", "profile.dev.lto=\\"thin\\""'
run lto-thin pass 'Test("t", "binexe", 2)' 'Test("t", "kinds", 2)'
flags ', "--config", "profile.dev.lto=\\"off\\""'
run lto-off pass 'Test("t", "binexe", 2)' 'Test("t", "kinds", 2)'
flags ''

# An edit to rustfmt's settings checks the formatting again and compiles nothing.
run settings-before pass 'Format("f", "fmtcfg")' 'Test("t", "fmtcfg", 2)' 'Clippy("c", "fmtcfg")'
printf 'hard_tabs = true\nmax_width = 120\n' > "$here/ws/rustfmt.toml"
before=$(ls "$here"/home/.cache/six-0.2/*/store | grep -vc lock-)
run settings-after pass 'Format("f", "fmtcfg")' 'Test("t", "fmtcfg", 2)' 'Clippy("c", "fmtcfg")'
echo "store entries added by the edit, locks not counted: $(( $(ls "$here"/home/.cache/six-0.2/*/store | grep -vc lock-) - before )) (the settings file, the skeleton with every .toml, Cargo's plan from it, the format check)"
printf 'hard_tabs = true\n' > "$here/ws/rustfmt.toml"
echo done
