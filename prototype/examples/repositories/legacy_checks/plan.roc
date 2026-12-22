# Analyzes and tests https://github.com/lishaduck/legacy_checks at d348e4e.
# Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Plan
import pf.Pub

checks = Pub.workspace({
	name: "//checks",
	root: "",
	sdk: Pub.flutter({ version: "3.47.7", sha256: "af7455f540df951184c7953fbe3cf884766e7541dacf8571f9f582db03dd6230" }),
	sources: ["_analysis_options", "flutter_checks", "legacy_checks"].map(|name| ["packages/${name}/pubspec.yaml", "packages/${name}/lib"]).join(),
	plugins: [],
})

command = |name, directory, argv, sources| Build.target(
	{ name: "//${name}", group: "checks", outputs: ["log"] },
	checks.and_then(|workspace| Pub.run(workspace, { name: "//checks:${name}", group: "checks", directory, argv, sources, inputs: [], outputs: [] })),
)

plan : Plan
plan = {
	outputs: [
		command("analyze", "", ["dart", "analyze", "--fatal-infos"], ["packages"]),
		command("test", "packages/legacy_checks", ["flutter", "test", "--no-pub"], ["packages/legacy_checks/test"]),
	],
}
