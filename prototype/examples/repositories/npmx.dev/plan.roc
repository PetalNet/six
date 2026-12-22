# Builds and tests https://github.com/npmx-dev/npmx.dev at 127c02d. Copy this to
# its root. Ten of its packages come from JSR. The members have no `scripts`, as
# the build of the documentation site downloads fonts.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

npmx = Pnpm.workspace({
	name: "//npmx",
	group: "npmx",
	root: "",
	node: Node.file(".node-version", Glibc),
	pins: "",
	config: [".npmrc", "pnpm-workspace.yaml", "patches"],
	sources: [],
	scripts: [],
	outputs: [],
	env: [],
}).with_origins(["https://npm.jsr.io"])

cli = npmx.and_then(
	|workspace| Pnpm.run(
		workspace,
		{
			name: "//npmx:cli",
			group: "npmx",
			member: "cli",
			args: ["run", "build"],
			modules: Shared,
			sources: [],
			inputs: [],
			outputs: ["dist"],
		},
	),
)

# The specs of the server's documentation pages, which `@deno/doc` parses. An
# install outside Six generates the lexicons in a hook.
docs = npmx.and_then(
	|workspace| Pnpm.run(
		workspace,
		{
			name: "//npmx:docs",
			group: "npmx",
			member: ".",
			args: ["exec", "sh", "-ec", "lex build --lexicons lexicons --out shared/types/lexicons --clear; vp test run --project unit --coverage.enabled=false test/unit/server/utils/docs"],
			modules: Shared,
			sources: ["vite.config.ts", "app", "config", "i18n", "lexicons", "modules", "scripts", "server", "shared", "test/fixtures/esm-sh", "test/unit"],
			inputs: [],
			outputs: [],
		},
	),
)

plan = [
	Build.target({ name: "//cli", group: "runtime", outputs: ["files"] }, cli),
	Build.target({ name: "//docs", group: "docs", outputs: ["log"] }, docs),
]
