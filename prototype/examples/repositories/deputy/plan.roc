# Typechecks https://github.com/lishaduck/deputy at 44b3500 after building its
# members. Copy this and node.lock, which pins the Node of its .nvmrc, to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Pnpm

deputy = Pnpm.workspace({
	name: "//deputy",
	group: "deputy",
	root: "",
	node: "node.lock",
	integrity: "",
	config: ["pnpm-workspace.yaml"],
	sources: [".gitignore"],
	scripts: ["typegen", "build"],
	outputs: ["dist", "src/typegen.d.ts"],
	env: [],
})

plan = [
	Build.target({ name: "//deputy:check", group: "runtime", outputs: ["log"] }, deputy.and_then(|workspace| Pnpm.run(workspace, { name: "//deputy:typecheck", group: "runtime", member: ".", args: ["run", "typecheck"], sources: ["tsconfig.json", "eslint.config.ts", "knip.config.ts", "node-modules-inspector.config.ts"], outputs: [] }))),
]
