#!/bin/bash
# A Cargo lint that needs the compiler (cargo::unused_dependencies) set to deny; an edit to Cargo.lock that changes no crate;
# and a linker argument for a C compiler driver in Cargo's configuration.
here=$(cd "$(dirname "$0")" && pwd); . <(sed -n '/^here=/p;/^run()/,/^}/p' "$here/cases.sh"); L=$here/logs
store() { ls "$here"/home/.cache/six-0.2/*/store | grep -v '^lock-\|^pending' | sort; }
S=$(ls -d "$here"/home/.cache/six-0.2/*/store)
cp "$here/ws/Cargo.toml" "$L/ws-Cargo.toml.keep"
printf '\n[workspace.lints.cargo]\nunused_dependencies = "deny"\n' >> "$here/ws/Cargo.toml"
run unused-deny fail 'Clippy("c", "plainlib")'
cp "$L/ws-Cargo.toml.keep" "$here/ws/Cargo.toml"

run lock-before pass 'Test("t", "hosts", 2)' 'Clippy("c", "hosts")'
store > "$L/store-before-lock.txt"
cp "$here/ws/Cargo.lock" "$L/ws-Cargo.lock.keep"
printf '# a comment that changes no crate\n' >> "$here/ws/Cargo.lock"
run lock-after pass 'Test("t", "hosts", 2)' 'Clippy("c", "hosts")'
store > "$L/store-after-lock.txt"
cp "$L/ws-Cargo.lock.keep" "$here/ws/Cargo.lock"
echo "store entries added by a comment in Cargo.lock:"
for k in $(comm -13 "$L/store-before-lock.txt" "$L/store-after-lock.txt"); do echo "  $(ls "$S/$k" | grep -v digest | tr '\n' ' ')"; done | sort | uniq -c

printf '[build]\nrustflags = ["--cfg", "from_config", "-C", "link-arg=-Wl,--as-needed"]\n\n[env]\nGREETING = "hello"\nDATA_FILE = { value = "envcfg/data.txt", relative = true }\n' > "$here/ws/.cargo/config.toml"
run wl-rustflags pass 'Test("t", "hosts", 2)'
cp "$L/config.toml.keep" "$here/ws/.cargo/config.toml"
echo done
