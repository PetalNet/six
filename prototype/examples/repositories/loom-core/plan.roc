# Checks https://github.com/PetalNet/loom-core at b956f8e, as the rust job of
# its CI does for core/. Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Cargo

core = {
	name: "//core",
	root: "core",
	sources: ["src", "examples", "vendor/ruma-client-api", "vendor/ruma-identifiers-validation"],
	member: "loom-core",
	features: [],
}

check = |name, build| Build.target({ name: "//rust:${name}", group: "rust", outputs: [] }, build)

plan = [
	check("format", Cargo.format(core)),
	check("clippy", Cargo.clippy(core)),
	check("test", Cargo.test(core)),
]
