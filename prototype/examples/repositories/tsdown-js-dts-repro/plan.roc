# Builds https://github.com/lishaduck/tsdown-js-dts-repro at c4b7ae4. Copy this
# and pnpm.pins to its root. `six build build` ends in the ATTW error that the
# repository reproduces, and `six build no-attw` skips that check.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Plan
import pf.Pnpm

build = Pnpm.script("build", { writes: ["dist"] })

no_attw = Pnpm.command("no-attw", ["run", "build", "--no-attw"], { writes: ["dist"] })

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node: Build.ready("node.lock"),
		pins: "pnpm.pins",
		config: [],
		reads: ["src", "tsconfig.json", "tsdown.config.ts", "README.md", "LICENSE"],
		root: [build, no_attw],
	}),
}
