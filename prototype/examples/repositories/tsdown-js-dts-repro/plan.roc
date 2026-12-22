# Builds https://github.com/lishaduck/tsdown-js-dts-repro at c4b7ae4. Copy this
# to its root. `six build` ends in the ATTW error that the repository reproduces,
# and `six build no-attw` skips that check.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Pnpm

repro = Pnpm.workspace({
	name: "//repro",
	group: "repro",
	root: "",
	node: Build.ready("node.lock"),
	integrity: "sha512-rSenlkG0nD5IGhaoBbqnGBegS74Go40X5g4urug/ahRsamiBJfV5LkjdW6MOfaUqXNpMOZK5zPMz+c4iOvhHSA==",
	config: [],
	sources: ["src", "tsconfig.json", "tsdown.config.ts", "README.md", "LICENSE"],
	scripts: [],
	outputs: [],
	env: [],
})

build = |group, args| Build.target({ name: "//repro:${group}", group, outputs: ["files"] }, repro.and_then(|workspace| Pnpm.run(workspace, { name: "//repro/${group}:build", group, member: ".", args: ["run", "build"].concat(args), modules: Shared, sources: [], inputs: [], outputs: ["dist"] })))

plan = [build("runtime", []), build("no-attw", ["--no-attw"])]
