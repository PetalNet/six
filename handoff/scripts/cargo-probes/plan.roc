app [run!] { pf: platform "runtime/main.roc", cargo: "cargo/package.roc", roc: "0.1.0" }

import pf.Build
import cargo.Cargo

run! : Str => I32
run! = |arch| {
	Cargo.workspace!({
		arch,
		library: "cargo-library",
		sources: ["plainlib", "native-sys", "fmtcfg", "lintdep", "lintuser", "benchy", "cliptoml", "binexe", "harnessless", "macros", "buildwarn", "filebang", "outdir", "linkargs", "linkargs2", "kinds", "cdy", "envcfg", "hosts", "scripterr", ".cargo", "rustfmt.toml", "clippy.toml"],
		flags: ["--config", "profile.dev.debug=\"line-tables-only\""],
		checks: [
			Clippy("clippy", "plainlib"),
			Test("test", "plainlib", 2),
			Coverage("cover", "plainlib", 2),
		],
	})
	Build.finish!({})
}
