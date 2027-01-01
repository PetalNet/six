#!/bin/bash
# One job for four checks, then every job renamed (no tool may run), then rustflags from two places of Cargo's configuration.
here=$(cd "$(dirname "$0")" && pwd); . <(sed -n '/^here=/p;/^run()/,/^}/p' "$here/cases.sh"); L=$here/logs
store() { ls "$here"/home/.cache/six-0.2/*/store | grep -v '^lock-\|^pending' | sort; }
run samejob2 pass 'Format("ci", "fmtcfg")' 'Clippy("ci", "plainlib")' 'Test("ci", "plainlib", 2)' 'Coverage("ci", "plainlib", 2)'
store > "$L/store-before-rename.txt"
run renamed pass 'Format("zz", "fmtcfg")' 'Clippy("yy", "plainlib")' 'Test("xx", "plainlib", 2)' 'Coverage("ww", "plainlib", 2)'
store > "$L/store-after-rename.txt"
echo "store entries added by renaming the four jobs: $(comm -13 "$L/store-before-rename.txt" "$L/store-after-rename.txt" | wc -l)"
"$here/extra2.sh" "$here/ws" aaa_target
run twoflags-aaa pass 'Test("t", "twoflags", 2)'
grep -h '^F' "$here"/home/.cache/six-0.2/*/store/*/plan/packages.tsv | sort | uniq -c
"$here/extra2.sh" "$here/ws" zzz_target
run twoflags-zzz pass 'Test("t", "twoflags", 2)'
cp "$L/config.toml.keep" "$here/ws/.cargo/config.toml"
echo done
