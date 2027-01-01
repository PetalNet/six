#!/bin/bash
# extra.sh DIR: adds this round's probe packages to the workspace in DIR (made by mkws.sh): one per suspected divergence in the new code.
set -e
cd "$1"
pkg() { mkdir -p $1/src; printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "%s"\n%s\n' "${1##*/}" "$2" "$3" > $1/Cargo.toml; }
new="sharedinc sibinc nonl benchplain vuser ltomix badkey"
sed -i "s|^members = \[|members = [$(for m in $new; do printf '\"%s\", ' $m; done)|; s|^resolver = \"3\"|exclude = [\"vend\"]\nresolver = \"3\"|" Cargo.toml
[ -f plan.roc ] && sed -i "s|sources: \[|sources: [$(for m in $new shared vend; do printf '\"%s\", ' $m; done)|" plan.roc

# A file at the project's root that a package includes, and a file in a sibling package's directory.
mkdir -p shared; printf 'a shared note\n' > shared/note.txt
pkg sharedinc 2021 ''
printf 'pub const NOTE: &str = include_str!("../../shared/note.txt");\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(super::NOTE, "a shared note\\n");\n    }\n}\n' > sharedinc/src/lib.rs
pkg sibinc 2021 ''
printf 'pub const OTHER: &str = include_str!("../../hosts/Cargo.toml");\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert!(super::OTHER.contains("hosts"));\n    }\n}\n' > sibinc/src/lib.rs

# A build script whose lines Cargo trims, and whose last line has no line break.
pkg nonl 2021 'build = "build.rs"'
printf 'fn main() {\n    print!("  cargo:rustc-cfg=indented  \\ncargo:rustc-cfg=last_no_newline");\n}\n' > nonl/build.rs
printf 'pub fn n() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn indented() {\n        assert!(cfg!(indented));\n    }\n    #[test]\n    fn last() {\n        assert!(cfg!(last_no_newline));\n    }\n}\n' > nonl/src/lib.rs

# A benchmark that brings its own main, as Criterion's do.
pkg benchplain 2021 '[[bench]]
name = "b"
harness = false'
printf 'pub fn b() -> u32 {\n    1\n}\n' > benchplain/src/lib.rs
mkdir -p benchplain/benches; printf 'fn main() {\n    assert_eq!(benchplain::b(), 1);\n}\n' > benchplain/benches/b.rs

# A package of the project that is no member of the workspace: Cargo compiles it from the root and Clippy does not check it.
pkg vend/vdep 2021 ''
printf 'pub fn here() -> &'"'"'static str {\n    file!()\n}\npub fn odd(v: &Vec<u32>) -> usize {\n    let unused = 1;\n    v.len()\n}\n' > vend/vdep/src/lib.rs
pkg vuser 2021 '[dependencies]
vdep = { path = "../vend/vdep" }'
printf 'pub fn u() -> &'"'"'static str {\n    vdep::here()\n}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n        assert_eq!(super::u(), "vend/vdep/src/lib.rs");\n    }\n}\n' > vuser/src/lib.rs

# A program, its library, a macro and another library, for link-time optimization.
pkg ltomix 2021 '[dependencies]
binexe = { path = "../binexe" }
macros = { path = "../macros" }
kinds = { path = "../kinds" }'
printf 'pub fn val() -> u32 {\n    macros::answer!() + binexe::hello().len() as u32 + kinds::kinds_answer()\n}\n' > ltomix/src/lib.rs
printf 'fn main() {\n    println!("{}", ltomix::val());\n}\n' > ltomix/src/main.rs
mkdir -p ltomix/tests; printf '#[test]\nfn runs() {\n    let out = std::process::Command::new(env!("CARGO_BIN_EXE_ltomix")).output().unwrap();\n    assert_eq!(String::from_utf8_lossy(&out.stdout), "89\\n");\n    assert_eq!(ltomix::val(), 89);\n}\n' > ltomix/tests/it.rs

# A build script that prints a key Cargo does not know in the new spelling: Cargo refuses the build.
pkg badkey 2021 'build = "build.rs"'
printf 'fn main() {\n    println!("cargo::bogus=1");\n}\n' > badkey/build.rs
printf 'pub fn k() {}\n' > badkey/src/lib.rs

for m in $new vdep; do
  printf '\n[[package]]\nname = "%s"\nversion = "0.1.0"\n' $m
  case $m in
    vuser) printf 'dependencies = [\n "vdep",\n]\n' ;;
    ltomix) printf 'dependencies = [\n "binexe",\n "kinds",\n "macros",\n]\n' ;;
  esac
done >> Cargo.lock
