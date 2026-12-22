# Checks https://github.com/PetalNet/loom-core at b956f8e, as the rust job of
# its CI does. Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Cargo

vendored = ["vendor/ruma-client-api", "vendor/ruma-identifiers-validation"]

core = { name: "//core", root: "core", sources: ["src", "examples"].concat(vendored), member: "loom-core", features: [] }

bridge = {
	name: "//bridge",
	root: "app/rust",
	sources: ["src"].concat(["Cargo.toml", "src"].concat(vendored).map(|path| "../../core/${path}")),
	member: "rust_lib_loom_spike",
	features: [],
}

check = |name, build| Build.target({ name: "//rust:${name}", group: "rust", outputs: [] }, build)

plan = [
	check("core-format", Cargo.format(core)),
	check("core-clippy", Cargo.clippy(core)),
	check("core-test", Cargo.test(core)),
	check("bridge-format", Cargo.format(bridge)),
	check("bridge-clippy", Cargo.clippy(bridge)),
]
