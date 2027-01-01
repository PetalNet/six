#!/bin/sh
# Checks tools/with-scripts and tools/run-script against what Cargo does with
# the lines a build script prints. Run from anywhere: sh tests/tools.sh
tools=$(cd "$(dirname "$0")/../tools" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0
check() { # check NAME EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then return; fi
    failed=1
    printf 'FAILED %s\n--- expected\n%s\n--- got\n%s\n' "$1" "$2" "$3"
}
args() { sh "$tools/with-scripts" "$@" -- printf '%s ' | sed 's/ $//'; }

cat > "$tmp/own" <<'END'
cargo::rustc-cfg=has_gen
cargo:rustc-check-cfg=cfg(has_gen, values("a b"))
cargo:rustc-env=FROM_SCRIPT=a value
cargo:rustc-link-lib=static=native
cargo:rustc-link-search=native=/out/lib
cargo:rustc-flags=-l z -L/opt/lib
cargo:rustc-link-arg=-Wl,--defsym=A=1,--gc-sections
cargo:rustc-link-arg-bins=--bins
cargo:rustc-link-arg-bin=tool=--tool
cargo:rustc-link-arg-bin=other=--other
cargo:rustc-link-arg-tests=--tests
cargo:rustc-link-arg-benches=--benches
cargo:rustc-link-arg-examples=--examples
cargo:rustc-cdylib-link-arg=--cdylib
cargo:warning=* is not a file pattern here
cargo:other=metadata
not a directive
END
common='--cfg has_gen --check-cfg cfg(has_gen, values("a b"))'
check 'a library gets the -l flags and no program arguments' \
    "$common -l static=native -L native=/out/lib -l z -L /opt/lib -C link-arg=--defsym=A=1 -C link-arg=--gc-sections" \
    "$(args own libs "$tmp/own")"
check 'a program beside a library gets its own arguments and no -l' \
    "$common -L native=/out/lib -L /opt/lib -C link-arg=--defsym=A=1 -C link-arg=--gc-sections -C link-arg=--bins -C link-arg=--tool" \
    "$(args own bins,bin=tool "$tmp/own")"
check 'a test' \
    "$common -L native=/out/lib -L /opt/lib -C link-arg=--defsym=A=1 -C link-arg=--gc-sections -C link-arg=--tests" \
    "$(args own tests "$tmp/own")"
check 'a library that is also a cdylib' \
    "$common -l static=native -L native=/out/lib -l z -L /opt/lib -C link-arg=--defsym=A=1 -C link-arg=--gc-sections -C link-arg=--cdylib" \
    "$(args own cdylib,libs "$tmp/own")"
check 'the script of a dependency gives only where its libraries are' \
    '-L native=/out/lib -L /opt/lib' \
    "$(args link "$tmp/own")"
check 'the variables reach the compiler' 'a value' \
    "$(sh "$tools/with-scripts" own - "$tmp/own" -- sh -c 'printf %s "$FROM_SCRIPT"')"
check 'a program that runs gets the variables and no arguments' 'a value:0' \
    "$(sh "$tools/with-scripts" env "$tmp/own" -- sh -c 'printf %s:%s "$FROM_SCRIPT" "$#"')"
check 'the command runs in the directory given' "$tmp" \
    "$(sh "$tools/with-scripts" dir "$tmp" -- sh -c 'pwd -P')"
printf '  cargo:rustc-cfg=indented \t\ncargo:rustc-flags=-L /*\ncargo::rustc-link-arg-cdylib=--new\ncargo:rustc-cfg=last' > "$tmp/odd"
check 'blanks around a line do not count, the last needs no line break, and no word is a file pattern' \
    '--cfg indented -L /* -C link-arg=--new --cfg last' \
    "$(args own cdylib "$tmp/odd")"

# run-script: what dependencies said becomes DEP_ variables, in both spellings.
cat > "$tmp/dep" <<'END'
cargo::metadata=root=/native/root
cargo::rustc-cfg=ignored
cargo:old-style=old value
cargo:rustc-link-lib=ignored
cargo:rustc-unknown=kept
cargo:warning=ignored
  cargo:spaced=trimmed	
END
printf 'cargo:last=no line break' >> "$tmp/dep"
cat > "$tmp/script" <<'END'
#!/bin/sh
echo "$DEP_NATIVE_ROOT|$DEP_NATIVE_OLD_STYLE|$DEP_NATIVE_RUSTC_UNKNOWN|${DEP_NATIVE_RUSTC_LINK_LIB-unset}|${DEP_NATIVE_WARNING-unset}|$DEP_NATIVE_SPACED|$DEP_NATIVE_LAST|$(pwd -P)"
END
chmod +x "$tmp/script"
mkdir "$tmp/pkg"
sh "$tools/run-script" "$tmp/pkg" "$tmp/o" '' dep NATIVE "$tmp/dep" -- "$tmp/script"
check 'run-script succeeds' 0 $?
check 'run-script passes on what dependencies said' "/native/root|old value|kept|unset|unset|trimmed|no line break|$(cd "$tmp/pkg" && pwd -P)" "$(cat "$tmp/o/output")"
check 'run-script makes the output directory' yes "$([ -d "$tmp/o/out" ] && echo yes)"

printf '#!/bin/sh\necho cargo::error=refused\n' > "$tmp/script"
sh "$tools/run-script" "$tmp/pkg" "$tmp/o" '' -- "$tmp/script" 2> "$tmp/err"
check 'a script that reports an error fails its step' 1 $?
check 'the error is shown' 'cargo::error=refused' "$(cat "$tmp/err")"
printf '#!/bin/sh\necho cargo:error=old spelling is metadata\nexit 3\n' > "$tmp/script"
sh "$tools/run-script" "$tmp/pkg" "$tmp/o" '' -- "$tmp/script" 2> /dev/null
check 'a failing script keeps its exit code' 3 $?
printf '#!/bin/sh\necho cargo:error=old spelling is metadata\n' > "$tmp/script"
sh "$tools/run-script" "$tmp/pkg" "$tmp/o" '' -- "$tmp/script" 2> /dev/null
check 'the old spelling of error is no error' 0 $?

# What Cargo refuses in a script's own lines, and what it takes.
said() { # said BINS LINE: the exit code of a script that prints LINE without a line break
    printf '#!/bin/sh\nprintf %%s "$LINE"\n' > "$tmp/script"
    LINE=$2 sh "$tools/run-script" "$tmp/pkg" "$tmp/o" "$1" -- "$tmp/script" 2> /dev/null
    echo $?
}
check 'an unknown key in the newer spelling fails' 1 "$(said '' 'cargo::bogus=1')"
check 'so does one after blanks' 1 "$(said '' '  cargo::bogus=1')"
check 'and a line without a value' 1 "$(said '' 'cargo::rustc-cfg')"
check 'an unknown key in the older spelling is metadata' 0 "$(said '' 'cargo:bogus=1')"
check 'an error counts on a last line without a line break' 1 "$(said '' 'cargo::error=refused')"
check 'every known key passes' 0 "$(said 'tool' 'cargo::metadata=a=b
cargo::rustc-flags=-l z
cargo::rustc-link-lib=z
cargo::rustc-link-search=/lib
cargo::rustc-link-arg-cdylib=-a
cargo::rustc-cdylib-link-arg=-a
cargo::rustc-link-arg-bins=-a
cargo::rustc-link-arg-bin=tool=-a
cargo::rustc-link-arg-tests=-a
cargo::rustc-link-arg-benches=-a
cargo::rustc-link-arg-examples=-a
cargo::rustc-link-arg=-a
cargo::rustc-cfg=a
cargo::rustc-check-cfg=cfg(a)
cargo::rustc-env=A=b
cargo::warning=a
cargo::rerun-if-changed=build.rs
cargo::rerun-if-env-changed=A')"
check 'an argument for the programs of a package without one fails' 1 "$(said '' 'cargo:rustc-link-arg-bins=-a')"
check 'an argument for a program the package has passes' 0 "$(said 'one,tool' 'cargo::rustc-link-arg-bin=tool=-a')"
check 'an argument for a program it has not fails' 1 "$(said 'one,tool' 'cargo:rustc-link-arg-bin=to=-a')"
check 'an argument for a program without a name fails' 1 "$(said 'tool' 'cargo::rustc-link-arg-bin=tool')"

[ $failed = 0 ] && echo 'all tools checks passed'
exit $failed
