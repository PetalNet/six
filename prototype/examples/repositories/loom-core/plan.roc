# Checks https://github.com/PetalNet/loom-core at b956f8e, as its CI
# does for Rust and for Dart lints. Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Cargo
import pf.Plan
import pf.Pub

vendored = ["vendor/ruma-client-api", "vendor/ruma-identifiers-validation"]

core = { name: "//core", root: "core", sources: ["src", "examples"].concat(vendored), member: "loom-core", features: [] }

bridge = {
	name: "//bridge",
	root: "app/rust",
	sources: ["src"].concat(["Cargo.toml", "src"].concat(vendored).map(|path| "../../core/${path}")),
	member: "rust_lib_loom_spike",
	features: [],
}

dart = Pub.workspace({
	name: "//dart",
	root: "",
	sdk: Pub.flutter({ version: "3.50.1", sha256: "4ad17fc8462fbcef2ba19ff4a78c0a16b7147fde1add8578e267ea62cdb92678" }),
	sources: ["contacts", "app", "ui", "tool/openbubbles_private"],
	plugins: [{ name: "flutter_hooks_lint_plugin", version: "0.8.1", sha256: "3894bc327a1d891a2fd6f8e250c5d332ec09ac7ed017939f24a121a10997d618" }],
})

analyze = dart.and_then(
	|workspace| Pub.run(
		workspace,
		{ name: "//dart:analyze", group: "dart", directory: "", argv: ["flutter", "analyze", "--no-pub"], sources: ["analysis_options.yaml"], inputs: [], outputs: [] },
	),
)

# The library that the Android app loads, for the CPUs that CI builds.
android = |name, cpu| Build.target(
	{ name: "//android:${name}", group: "android", outputs: ["library"] },
	Cargo.android({
		name: bridge.name,
		root: bridge.root,
		sources: bridge.sources,
		member: bridge.member,
		features: bridge.features,
		cpu,
		api: 24,
		ndk: { release: "r28c", sha256: "dfb20d396df28ca02a8c708314b814a4d961dc9074f9a161932746f815aa552f" },
	}).and_then(|graph| Cargo.compile(graph.root)),
)

check = |name, build| Build.target({ name: "//rust:${name}", group: "rust", outputs: [] }, build)

plan : Plan
plan = {
	outputs: [
		check("core-format", Cargo.format(core)),
		check("core-clippy", Cargo.clippy(core)),
		check("core-test", Cargo.test(core)),
		check("bridge-format", Cargo.format(bridge)),
		check("bridge-clippy", Cargo.clippy(bridge)),
		Build.target({ name: "//lints", group: "dart", outputs: ["log"] }, analyze),
		android("arm64", Arm64),
		android("x64", X64),
	],
}
