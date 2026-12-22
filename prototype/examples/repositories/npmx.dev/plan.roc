# Builds and tests https://github.com/npmx-dev/npmx.dev at 127c02d. Copy this to
# its root. Ten of its packages come from JSR. Only the command-line tool is
# built, as the build of the documentation site downloads fonts.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Node
import pf.Plan
import pf.Pnpm

build = Pnpm.script("build", { writes: ["dist"] })

# The specs of the server's documentation pages, which `@deno/doc` parses. An
# install outside Six generates the lexicons in a hook.
docs = Pnpm.command(
	"docs",
	["exec", "sh", "-ec", "lex build --lexicons lexicons --out shared/types/lexicons --clear; vp test run --project unit --coverage.enabled=false test/unit/server/utils/docs"],
	{ reads: ["vite.config.ts", "app", "config", "i18n", "lexicons", "modules", "scripts", "server", "shared", "test/fixtures/esm-sh", "test/unit"] },
)

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node: Node.file(".node-version", Glibc),
		config: [".npmrc", "pnpm-workspace.yaml", "patches"],
		origins: ["https://npm.jsr.io"],
		root: [docs],
		each_package: [build],
		only: ["cli"],
	}),
}
