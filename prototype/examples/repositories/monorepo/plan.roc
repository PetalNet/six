# Builds the web apps of https://github.com/PetalNet/monorepo at 9ea30d9. Copy
# this and six.pins to its root. `better-sqlite3` 12, which Prisma's adapter uses,
# downloads a binary when it installs, so set its `build` to false in
# pnpm-workspace.yaml. petalboard and slide then build, but need it to run.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

petalnet = Pnpm.workspace({
	name: "//petalnet",
	group: "petalnet",
	root: "",
	node: Node.file("pnpm-lock.yaml", Glibc),
	pins: "six.pins",
	config: ["pnpm-workspace.yaml", "patches"],
	sources: ["tsconfig.json", "tools/verify-grove-production-boundary.ts"],
	scripts: ["prepare", "build"],
	outputs: ["build", "dist", "storybook-static"],
	env: [{ name: "DATABASE_URL", value: "file:/tmp/build.db" }],
})

web = |name| Build.target({ name: "//${name}", group: name, outputs: ["files"] }, petalnet.and_then(|workspace| Pnpm.build(workspace, "apps/${name}")))

apps = ["astrolabe", "chaos", "clarity-mcp", "collegemap", "github-plantuml", "grove", "label-studio", "numbat-sheet", "petalboard", "slide", "storybook", "tasks", "turbo-cache", "whoami"].map(web)

plan = [Build.all(apps).and_then(|built| Build.group("//apps", "runtime", built))].concat(apps)
