# Builds and tests https://github.com/leoafarias/fvm at 3a78141. Copy this to
# its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Plan
import pf.Pub

fvm = Pub.workspace({
	name: "//fvm",
	root: "",
	sdk: Pub.dart({
		version: "3.14.5",
		amd64: "c12faf4e7179d93dc156380066e5a7065bbc31e5ad2118e6f0747c25402d6dad",
		arm64: "01ba312da655bfdbf22792b25bf2608ca110a34f28fd3d9820597ea362f97eb8",
	}),
	sources: ["lib"],
	plugins: [],
})

command = |name, argv, sources, outputs| Build.target(
	{ name: "//${name}", group: "fvm", outputs: ["log", "files"] },
	fvm.and_then(|workspace| Pub.run(workspace, { name: "//fvm:${name}", group: "fvm", directory: "", argv, sources, inputs: [], outputs })),
)

plan : Plan
plan = {
	outputs: [
		command("compile", ["dart", "compile", "exe", "bin/main.dart", "-o", "fvm"], ["bin"], ["fvm"]),
		command("analyze", ["dart", "analyze", "bin", "lib"], ["bin", "analysis_options.yaml"], []),
		command("test", ["dart", "test", "test/utils/compare_semver_test.dart", "test/src/utils/convert_posix_path_test.dart", "test/version_format_test.dart"], ["test", "dart_test.yaml"], []),
	],
}
