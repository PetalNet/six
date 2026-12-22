# Builds, checks and tests https://github.com/PetalNet/lishaduck-resume at
# 19f6fb3. Copy this and six.pins to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

resume = Pnpm.workspace({
	name: "//resume",
	group: "resume",
	root: "",
	node: Node.release("26.13.1", Glibc),
	pins: "six.pins",
	config: ["pnpm-workspace.yaml", "patches"],
	sources: ["astro.config.ts", "tsconfig.json", "src"],
	scripts: [],
	outputs: [],

	# The machine that deploys it has no AVX, which the native bindings need, so
	# load the WebAssembly ones, and fail rather than fall back.
	env: [{ name: "NAPI_RS_FORCE_WASI", value: "error" }],
})

pnpm = |name, args, modules, sources, output, outputs| Build.target(
	{ name: "//${name}", group: name, outputs: [output] },
	resume.and_then(|workspace| Pnpm.run(workspace, { name: "//resume:${name}", group: "resume", member: ".", args, modules, sources, inputs: [], outputs })),
)

plan = [
	# Astro tries its native compiler first even so, so that one has to go.
	pnpm("site", ["exec", "sh", "-c", "rm -r node_modules/.pnpm/@astrojs+compiler-binding-linux-x64-gnu@* && pnpm build"], Copied, ["public"], "files", ["dist"]),
	pnpm("check", ["check"], Shared, [], "log", []),
	pnpm("test", ["test"], Shared, [], "log", []),
]
