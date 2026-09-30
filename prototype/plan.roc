# Pure application configuration. The platform owns the host and execution.
app [plan] { pf: platform "platform/main.roc", roc: "nightly-2026-09-12-220fd47" }

import pf.Build
import pf.Cargo

generate = Build.task(
	"//app:generate",
	"internal",
	Cargo.run({
		root: "generator",
		sources: ["src/main.rs"],
		inputs: [Build.source("demo/src/message.txt", "template.txt")],
		args: ["template.txt", Build.output_path("message.txt")],
		outputs: [Build.output("message", "message.txt")],
	}),
)

server_action = |features| Cargo.binary({
	root: "demo",
	binary: "six-demo",
	sources: ["build.rs", "src/main.rs"],
	inputs: [Build.artifact(generate, "message", "generated/message.txt")],
	env: [{ name: "SIX_GENERATED_MESSAGE", value: Build.input_path("generated/message.txt") }],
	features,
})

server = Build.task("//app:server", "runtime", server_action([]))

docgen = Build.group("//tools:docgen", "docs", [])

plan = [
	generate,
	server,
	Build.task("//app:probe", "probe", server_action(["probe"])),
	docgen,
	Build.group("//app:docs", "docs", [server, docgen]),
	Build.group("//app:test", "test", [server]),
]
