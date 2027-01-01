#!/bin/bash
# extra2.sh DIR NAME [SYSROOT]: adds the package `twoflags` and gives Cargo's configuration rustflags in two places:
# build.rustflags (--cfg from_config) and target.'cfg(unix)'.rustflags (--cfg NAME). Cargo uses the target's alone.
# With SYSROOT, both lists also carry --sysroot /std, which real Cargo in cbox.sh needs once RUSTFLAGS is unset.
set -e
cd "$1"; name=$2; sys=${3:+\"--sysroot\", \"/std\", }
if [ ! -d twoflags ]; then
  mkdir -p twoflags/src; printf '[package]\nname = "twoflags"\nversion = "0.1.0"\nedition = "2021"\n' > twoflags/Cargo.toml
  sed -i 's|^members = \[|members = ["twoflags", |' Cargo.toml
  [ -f plan.roc ] && sed -i 's|sources: \[|sources: ["twoflags", |' plan.roc
  printf '\n[[package]]\nname = "twoflags"\nversion = "0.1.0"\n' >> Cargo.lock
fi
printf 'pub fn f() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn target_flags_alone() {\n        assert!(cfg!(%s), "the flags of target.cfg(unix).rustflags are missing");\n        assert!(!cfg!(from_config), "build.rustflags were used although the target sets its own");\n    }\n}\n' "$name" > twoflags/src/lib.rs
printf '[build]\nrustflags = [%s"--cfg", "from_config"]\n\n[target.'"'"'cfg(unix)'"'"']\nrustflags = [%s"--cfg", "%s"]\n\n[env]\nGREETING = "hello"\nDATA_FILE = { value = "envcfg/data.txt", relative = true }\n' "$sys" "$sys" "$name" > .cargo/config.toml
