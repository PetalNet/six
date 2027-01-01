#!/bin/bash
# Creates the probe workspace review10/ws: one small package per suspected divergence.
set -e
here=$(cd "$(dirname "$0")" && pwd); W=$here/ws; RS=$here/../rs
rm -rf "$W"; mkdir -p "$W"; cd "$W"
# The working tree's runtime and Cargo package; sync.sh compiles the library program.
"$here/sync.sh"
cp $here/plan.roc.keep plan.roc
members="plainlib native-sys fmtcfg lintdep lintuser benchy cliptoml binexe harnessless macros buildwarn filebang outdir linkargs linkargs2 kinds cdy envcfg hosts scripterr"
pkg() { # pkg NAME EDITION EXTRA
  mkdir -p $1/src; printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "%s"\n%s\n' "$1" "$2" "$3" > $1/Cargo.toml; }
{ echo '[workspace]'; echo "members = [$(for m in $members; do printf '"%s", ' $m; done)]"; echo 'resolver = "3"'; echo; echo '[workspace.lints.clippy]'; echo 'needless_return = "allow"'; } > Cargo.toml
printf 'hard_tabs = true\n' > rustfmt.toml
printf 'too-many-arguments-threshold = 2\n' > clippy.toml

pkg plainlib 2024 'build = "build.rs"
[dependencies]
libc = "0.2"
cfg-if = "1"
native-sys = { path = "../native-sys" }
[lints]
workspace = true'
cat > plainlib/build.rs <<'E'
use std::{env, fs, path::Path};
fn main() {
    let out = env::var("OUT_DIR").unwrap();
    let root = env::var("DEP_NATIVE_ROOT").expect("DEP_NATIVE_ROOT");
    let old = env::var("DEP_NATIVE_OLD_STYLE").expect("DEP_NATIVE_OLD_STYLE");
    fs::write(Path::new(&out).join("gen.rs"), format!("pub const ROOT: &str = {root:?}; pub const OLD: &str = {old:?};")).unwrap();
    let mut vars: Vec<String> = env::vars().map(|(k, v)| format!("{k}={v}")).collect();
    vars.sort();
    fs::write(Path::new(&out).join("env.txt"), vars.join("\n")).unwrap();
    println!("cargo::rustc-cfg=has_gen");
    println!("cargo::rustc-check-cfg=cfg(has_gen)");
    println!("cargo:rustc-env=PLAIN_ENV=from script");
}
E
cat > plainlib/src/lib.rs <<'E'
include!(concat!(env!("OUT_DIR"), "/gen.rs"));
#[cfg(has_gen)]
pub fn plain() -> &'static str {
    env!("PLAIN_ENV")
}
pub fn pid() -> i32 {
    unsafe { libc::getpid() }
}
cfg_if::cfg_if! {
    if #[cfg(unix)] { pub fn os() -> &'static str { "unix" } } else { pub fn os() -> &'static str { "other" } }
}
pub fn ret(x: u32) -> u32 {
    return x;
}
pub fn uncovered(x: u32) -> u32 {
    x + 1
}
#[cfg(test)]
mod tests {
    #[test]
    fn t() {
        assert_eq!(super::ROOT, "/native/root");
        assert_eq!(super::plain(), "from script");
        assert_eq!(super::os(), "unix");
        assert!(super::pid() > 0);
        assert_eq!(super::ret(2), 2);
    }
}
E
mkdir plainlib/tests; printf '#[test]\nfn it() {\n    assert_eq!(plainlib::OLD, "old value");\n}\n' > plainlib/tests/it.rs

pkg native-sys 2021 'links = "native"
build = "build.rs"'
printf 'fn main() {\n    println!("cargo::metadata=root=/native/root");\n    println!("cargo:old-style=old value");\n}\n' > native-sys/build.rs
printf 'pub fn n() {}\n' > native-sys/src/lib.rs

pkg fmtcfg 2021 ''
printf 'pub fn f() -> u32 {\n\t1\n}\n' > fmtcfg/src/lib.rs

pkg lintdep 2021 ''
printf 'pub fn dep(x: u32) -> u32 {\n    let y = x;\n    y\n}\npub fn odd(v: &Vec<u32>) -> usize {\n    v.len()\n}\n' > lintdep/src/lib.rs
pkg lintuser 2021 '[dependencies]
lintdep = { path = "../lintdep" }'
printf 'pub fn user() -> u32 {\n    lintdep::dep(1)\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(super::user(), 1);\n    }\n}\n' > lintuser/src/lib.rs

pkg benchy 2021 ''
printf 'pub fn b() {}\n' > benchy/src/lib.rs
mkdir benchy/benches; printf 'fn helper() {\n    let x = 1;\n}\n' > benchy/benches/bb.rs

pkg cliptoml 2021 ''
printf 'pub fn three(a: u32, b: u32, c: u32) -> u32 {\n    a + b + c\n}\n' > cliptoml/src/lib.rs

pkg binexe 2021 ''
printf 'pub fn hello() -> &'"'"'static str {\n    "hello"\n}\n' > binexe/src/lib.rs
printf 'fn main() {\n    println!("{}", binexe::hello());\n}\n' > binexe/src/main.rs
mkdir binexe/tests
printf '#[test]\nfn uses_lib() {\n    assert_eq!(binexe::hello(), "hello");\n}\n' > binexe/tests/uselib.rs
printf '#[test]\nfn runs() {\n    let out = std::process::Command::new(env!("CARGO_BIN_EXE_binexe")).output().unwrap();\n    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello\\n");\n}\n' > binexe/tests/exe.rs

pkg harnessless 2021 '[[test]]
name = "custom"
harness = false'
printf 'pub fn h() {}\n' > harnessless/src/lib.rs
mkdir harnessless/tests; printf 'fn main() {\n    eprintln!("custom harness ran and found a failure");\n    std::process::exit(1);\n}\n' > harnessless/tests/custom.rs

pkg macros 2021 '[lib]
proc-macro = true'
printf 'use proc_macro::TokenStream;\n#[proc_macro]\npub fn answer(_: TokenStream) -> TokenStream {\n    "42".parse().unwrap()\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(1 + 1, 2);\n    }\n}\n' > macros/src/lib.rs

pkg buildwarn 2021 'build = "build.rs"'
printf 'fn main() {\n    let unused = 1;\n}\n' > buildwarn/build.rs
printf 'pub fn w() {}\n' > buildwarn/src/lib.rs

pkg filebang 2021 ''
printf 'pub fn here() -> &'"'"'static str {\n    file!()\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn rel() {\n        assert_eq!(super::here(), "filebang/src/lib.rs");\n    }\n}\n' > filebang/src/lib.rs

pkg outdir 2021 'build = "build.rs"'
printf 'fn main() {\n    let out = std::env::var("OUT_DIR").unwrap();\n    std::fs::write(format!("{out}/data.txt"), "data").unwrap();\n    println!("cargo:rustc-env=RT_ENV=1");\n}\n' > outdir/build.rs
printf 'pub fn o() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn reads_out_dir() {\n        assert_eq!(std::fs::read_to_string(concat!(env!("OUT_DIR"), "/data.txt")).unwrap(), "data");\n    }\n    #[test]\n    fn script_env_at_run_time() {\n        assert_eq!(std::env::var("RT_ENV").as_deref(), Ok("1"));\n    }\n}\n' > outdir/src/lib.rs

for n in linkargs linkargs2; do
pkg $n 2021 'build = "build.rs"'
printf 'unsafe extern "C" {\n    static MARKER: u8;\n}\nfn main() {\n    println!("{:p}", &raw const MARKER);\n}\n' > $n/src/main.rs
done
sed -i 's/edition = "2021"/edition = "2024"/' linkargs/Cargo.toml linkargs2/Cargo.toml
printf 'fn main() {\n    println!("cargo:rustc-link-arg-bins=--defsym=MARKER=42");\n}\n' > linkargs/build.rs
printf 'fn main() {\n    println!("cargo:rustc-link-arg=-Wl,--defsym=MARKER=42");\n}\n' > linkargs2/build.rs

# A library of three kinds that its own test links, and one that nothing can link.
pkg kinds 2021 '[lib]
crate-type = ["lib", "cdylib", "staticlib"]'
printf '#[unsafe(no_mangle)]\npub extern "C" fn kinds_answer() -> u32 {\n    42\n}\n' > kinds/src/lib.rs
sed -i 's/edition = "2021"/edition = "2024"/' kinds/Cargo.toml
mkdir kinds/tests; printf '#[test]\nfn links_the_library() {\n    assert_eq!(kinds::kinds_answer(), 42);\n}\n' > kinds/tests/it.rs
pkg cdy 2024 '[lib]
crate-type = ["cdylib", "staticlib"]'
printf '#[unsafe(no_mangle)]\npub extern "C" fn cdy_answer() -> u32 {\n    7\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(super::cdy_answer(), 7);\n    }\n}\n' > cdy/src/lib.rs

# What Cargo's configuration sets: a flag for every compiler and two variables.
mkdir .cargo
printf '[build]\nrustflags = ["--cfg", "from_config"]\n\n[env]\nGREETING = "hello"\nDATA_FILE = { value = "envcfg/data.txt", relative = true }\n' > .cargo/config.toml
pkg envcfg 2021 '[lints.rust]
unexpected_cfgs = { level = "warn", check-cfg = ["cfg(from_config)"] }'
printf 'data\n' > envcfg/data.txt
printf 'pub fn configured() -> bool {\n    cfg!(from_config)\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn flag_and_variables() {\n        assert!(super::configured());\n        assert_eq!(env!("GREETING"), "hello");\n        assert_eq!(std::env::var("GREETING").as_deref(), Ok("hello"));\n        assert_eq!(std::fs::read_to_string(std::env::var("DATA_FILE").unwrap()).unwrap(), "data\\n");\n    }\n}\n' > envcfg/src/lib.rs

pkg hosts 2021 ''
printf 'pub fn h() {}\n#[cfg(test)]\nmod tests {\n    use std::net::ToSocketAddrs;\n    #[test]\n    fn localhost_resolves() {\n        assert!("localhost:80".to_socket_addrs().unwrap().any(|a| a.ip().is_loopback()));\n    }\n}\n' > hosts/src/lib.rs

pkg scripterr 2021 'build = "build.rs"'
printf 'fn main() {\n    println!("cargo::error=the script refuses");\n}\n' > scripterr/build.rs
printf 'pub fn e() {}\n' > scripterr/src/lib.rs

{ echo '# This file is automatically @generated by Cargo.'; echo '# It is not intended for manual editing.'; echo 'version = 4'
for m in $(echo $members cfg-if libc | tr ' ' '\n' | sort); do
  echo; echo '[[package]]'; echo "name = \"$m\""
  case $m in
    cfg-if) echo 'version = "1.0.5"'; echo 'source = "registry+https://github.com/rust-lang/crates.io-index"'; echo 'checksum = "4e7648175b45a9a48536d676f68d918270699102aa8dab5496df06904c914600"' ;;
    libc) echo 'version = "0.2.192"'; echo 'source = "registry+https://github.com/rust-lang/crates.io-index"'; echo 'checksum = "8cccbe505377e09edd634cc071be482879f2a2c6e8503a71693da34dba924308"' ;;
    plainlib) echo 'version = "0.1.0"'; printf 'dependencies = [\n "cfg-if",\n "libc",\n "native-sys",\n]\n' ;;
    lintuser) echo 'version = "0.1.0"'; printf 'dependencies = [\n "lintdep",\n]\n' ;;
    *) echo 'version = "0.1.0"' ;;
  esac
done; } > Cargo.lock
