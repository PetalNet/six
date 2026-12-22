# Runs the checks of https://github.com/lishaduck/dotdev at 60f0f7d. Copy this
# to its root. Its `build` script also needs Elm packages, which no lockfile pins.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

dotdev = Pnpm.workspace({
	name: "//dotdev",
	group: "dotdev",
	root: "",
	node: Node.file("pnpm-lock.yaml", Glibc),
	integrity: "",
	config: ["pnpm-workspace.yaml", "patches"],
	sources: [],
	scripts: [],
	outputs: [],
	env: [],
})

check = |script, sources| Build.target(
	{ name: "//check:${script}", group: "runtime", outputs: ["log"] },
	dotdev.and_then(|workspace| Pnpm.run(workspace, { name: "//dotdev:${script}", group: "dotdev", member: ".", args: ["run", script], sources, outputs: [] })),
)

elm = ["elm.json", "app", "review", "script", "src"]

typescript = ["tsconfig.json", "index.ts", "elm-pages.config.mjs"]

markdown = [".markdownlint-cli2.jsonc", "README.md", "content"]

plan = [
	check("typecheck", typescript),
	check("lint:markdown", markdown),
	check("format:elm:check", elm),
	check("format:prettier:check", elm.concat(typescript).concat(markdown).concat([".gitignore", ".prettierignore", ".prettierrc.json", ".github", ".vscode", "codegen", "style.css", "lychee.toml", "public"])),
]
