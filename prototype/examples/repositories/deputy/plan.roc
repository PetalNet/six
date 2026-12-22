# Typechecks https://github.com/lishaduck/deputy at 44b3500 after building its
# packages. Copy this to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Node
import pf.Plan
import pf.Pnpm

typegen = Pnpm.script("typegen", { writes: ["src/typegen.d.ts"] })

build = Pnpm.script("build", { needs: [typegen], writes: ["dist"] })

typecheck = Pnpm.script(
	"typecheck",
	{
		needs: [build],
		reads: ["tsconfig.json", "eslint.config.ts", "knip.config.ts", "node-modules-inspector.config.ts"],
	},
)

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node: Node.file(".nvmrc", Musl),
		reads: [".gitignore"],
		root: [typecheck],
		each_package: [typegen, build],
	}),
}
