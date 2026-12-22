# Runs a script of the pnpm workspace in ../pnpm, for check-windows.cmd.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Plan
import pf.Pnpm

pnpm_report = Pnpm.install({
	name: "//pnpm",
	group: "pnpm",
	root: "pnpm",
	node: Build.ready("node.lock"),
	pins: "",
	config: ["pnpm-workspace.yaml"],
	sources: [],
	scripts: ["build"],
	outputs: ["dist"],
	env: [],
}).and_then(|workspace| Pnpm.run(workspace, { name: "//pnpm:start", group: "pnpm", member: ".", args: ["--silent", "start"], modules: Shared, sources: [], inputs: [], outputs: [] }))

plan : Plan
plan = { outputs: [Build.target({ name: "//pnpm:app", group: "runtime", outputs: ["log"] }, pnpm_report)] }
