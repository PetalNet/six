# Builds, checks and tests https://github.com/PetalNet/lishaduck-resume at
# 19f6fb3. Copy this and six.pins to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Node
import pf.Plan
import pf.Pnpm

# Astro tries its native compiler first in spite of `env`, so that one has to go.
site = Pnpm.command(
	"site",
	["exec", "sh", "-c", "rm -r node_modules/.pnpm/@astrojs+compiler-binding-linux-x64-gnu@* && pnpm build"],
	{ reads: ["public"], writes: ["dist"], modules: Copied },
)

check = Pnpm.script("check", {})

test = Pnpm.script("test", {})

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node: Node.release("26.13.1", Glibc),
		pins: "six.pins",
		config: ["pnpm-workspace.yaml", "patches"],
		reads: ["astro.config.ts", "tsconfig.json", "src"],
		root: [site, check, test],

		# The machine that deploys it has no AVX, which the native bindings need, so
		# load the WebAssembly ones, and fail rather than fall back.
		env: [{ name: "NAPI_RS_FORCE_WASI", value: "error" }],
	}),
}
