#!/bin/bash
# extra3.sh DIR: adds `natlib`, a package whose build script compiles a C file with the library's cc and ar tools and prints
# rustc-link-lib and rustc-link-search: Cargo gives -l to the library alone, and its program, test and dependents link through it.
set -e
cd "$1"
mkdir -p natlib/src natlib/tests natuser/src
printf '[package]\nname = "natlib"\nversion = "0.1.0"\nedition = "2021"\nbuild = "build.rs"\nlinks = "nat"\n' > natlib/Cargo.toml
printf 'int nat_answer(void) { return 7; }\n' > natlib/src/nat.c
cat > natlib/build.rs <<'E'
use std::{env, process::Command};
fn main() {
    let out = env::var("OUT_DIR").unwrap();
    let cc = env::var("CC").unwrap_or("cc".into());
    let ar = env::var("AR").unwrap_or("ar".into());
    assert!(Command::new(cc).args(["-c", "src/nat.c", "-o"]).arg(format!("{out}/nat.o")).status().unwrap().success());
    assert!(Command::new(ar).arg("crs").arg(format!("{out}/libnat.a")).arg(format!("{out}/nat.o")).status().unwrap().success());
    println!("cargo:rustc-link-lib=static=nat");
    println!("cargo:rustc-link-search=native={out}");
}
E
printf 'unsafe extern "C" {\n    fn nat_answer() -> i32;\n}\npub fn answer() -> i32 {\n    unsafe { nat_answer() }\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn unit() {\n        assert_eq!(super::answer(), 7);\n    }\n}\n' > natlib/src/lib.rs
sed -i 's/edition = "2021"/edition = "2024"/' natlib/Cargo.toml
printf 'fn main() {\n    println!("{}", natlib::answer());\n}\n' > natlib/src/main.rs
printf '#[test]\nfn through_the_library() {\n    assert_eq!(natlib::answer(), 7);\n    let out = std::process::Command::new(env!("CARGO_BIN_EXE_natlib")).output().unwrap();\n    assert_eq!(String::from_utf8_lossy(&out.stdout), "7\\n");\n}\n' > natlib/tests/it.rs
printf '[package]\nname = "natuser"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\nnatlib = { path = "../natlib" }\n' > natuser/Cargo.toml
printf 'pub fn twice() -> i32 {\n    natlib::answer() * 2\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(super::twice(), 14);\n    }\n}\n' > natuser/src/lib.rs
sed -i 's|^members = \[|members = ["natlib", "natuser", |' Cargo.toml
[ -f plan.roc ] && sed -i 's|sources: \[|sources: ["natlib", "natuser", |' plan.roc
printf '\n[[package]]\nname = "natlib"\nversion = "0.1.0"\n\n[[package]]\nname = "natuser"\nversion = "0.1.0"\ndependencies = [\n "natlib",\n]\n' >> Cargo.lock
