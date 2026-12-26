# Checks https://github.com/PetalNet/loom-core at 4cc49e1, as its CI
# does for Rust and for Dart lints. Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Cargo
import pf.Ci
import pf.Plan
import pf.Pub

# The core shares its directory with the bridge and a Flutter package.
crate : Str, Str -> Cargo.Member
crate = |name, member| { name, root: "", sources: ["core/Cargo.toml", "core/src", "core/examples"], member, features: [] }

core = crate("//core", "loom-core")

bridge = crate("//bridge", "rust_lib_loom_spike")

dart = Pub.workspace({
	name: "//dart",
	root: "",
	sdk: Pub.flutter({ version: "3.50.1", sha256: "4ad17fc8462fbcef2ba19ff4a78c0a16b7147fde1add8578e267ea62cdb92678" }),
	sources: ["contacts", "core", "ui", "tool"],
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

plan : Plan
plan = {
	outputs: [android("arm64", Arm64), android("x64", X64)],
	workflows: [
		Ci.workflow(
			"ci",
			{
				on: [Push("main"), PullRequest],
				jobs: [
					Cargo.ci_defaults(core),
					Ci.job("bridge", [Cargo.format(bridge), Cargo.clippy(bridge)]),
					Ci.job("dart", [analyze]),
				],
			},
		),
	],
}
