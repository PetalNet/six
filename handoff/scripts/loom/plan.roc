app [run!] { pf: platform "runtime/main.roc", cargo: "cargo/package.roc", roc: "0.1.0" }

import pf.Build
import cargo.Cargo

run! : Str => I32
run! = |arch| {
	Cargo.workspace!({
		arch,
		library: "cargo-library",
		sources: [
			"core/Cargo.toml",
			"core/src",
			"core/examples",
			"core/testdata",
			"core/rust/Cargo.toml",
			"core/rust/src",
			"preview/Cargo.toml",
			"preview/src",
			"vendor/matrix-sdk",
			"vendor/matrix-sdk-indexeddb",
			"vendor/ruma-client-api",
			"vendor/ruma-html",
			"vendor/ruma-identifiers-validation",
		],
		flags: ["--config", "profile.dev.debug=\"line-tables-only\"", "--config", "resolver.feature-unification=\"workspace\"", "-Zfeature-unification"],
		checks: [
			Format("format", "loom-core"),
			Format("format", "rust_lib_loom_spike"),
			Clippy("clippy", "loom-core"),
			Clippy("clippy", "rust_lib_loom_spike"),
			Clippy("clippy", "loom-preview"),
			Coverage("test", "loom-core", 8),
			Coverage("test", "loom-preview", 8),
		],
	})
	Build.finish!({})
}
