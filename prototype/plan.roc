# Pure application configuration. The platform owns the host and execution.
app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Cargo
import pf.Package
import pf.Plan
import pf.Pnpm
import pf.Zig
import Packages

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

demo = |name, group, features| Build.target(
	{ name, group, outputs: ["six-demo"] },
	generate.and_then(
		|message| Cargo.binary({
			root: "demo",
			binary: "six-demo",
			sources: ["build.rs", "src/main.rs"],
			inputs: [Build.artifact(message, "message", "generated/message.txt")],
			env: [{ name: "SIX_GENERATED_MESSAGE", value: Build.input_path("generated/message.txt") }],
			features,
		}).and_then(|action| Build.task("${name}/cargo", "demo", action)),
	),
)

server = demo("//app:server", "runtime", [])

example = |group, report, inputs| server.and_then(
	|built| Build.task(
		"//app:${group}",
		group,
		Cargo.run({
			root: "generator",
			sources: [],
			inputs: [Build.source("demo/example.rs", "src/main.rs"), Build.artifact(built, "six-demo", "six-demo")].concat(inputs),
			args: [group, Build.output_path(report)],
			outputs: [Build.output(report, report)],
		}),
	),
)

# Cargo's own plan decides which crates to compile, each as a cached action.
crates = Cargo.unit_graph({
	name: "//cargo:app",
	root: "examples/cargo",
	sources: ["app", "casual", "formal", "words"],
	member: "app",
	binary: "app",
	features: [],
}).and_then(|graph| Cargo.compile(graph.root))

# A Rust program links a library that Zig builds, and a Zig program links one
# that Cargo plans and rustc builds. Zig links musl into its programs, so the
# library is for musl too.
interop = "examples/interop"

zig_spec = |name, main, output| { name, main, output, group: "interop", root: interop, sources: [], inputs: [], extra: [], link: [], system: [], optimize: Safe }

checksum = Zig.library(zig_spec("//interop:checksum", "checksum.zig", "libchecksum.a"))

rust_program = checksum.and_then(
	|built| Cargo.unit_graph({ name: "//interop:report", root: interop, sources: ["report", "text"], member: "report", binary: "report", features: [] }).and_then(
		|graph| Cargo.link(graph.root, [{ built, output: "libchecksum.a" }]),
	),
)

zig_program = Cargo.library_graph({ name: "//interop:text", root: interop, sources: ["report", "text"], member: "text", features: [], libc: Musl }).and_then(
	|graph| Cargo.compile(graph.root).and_then(
		|built| Zig.executable({
			..zig_spec("//interop:count/link", "main.zig", "count"),
			link: [{ built, output: graph.root.output }],
			system: ["c", "unwind"],
		}),
	),
)

# The pnpm that package.json pins installs from tarballs that Six downloads,
# then each member's scripts run as cached actions.
pnpm_report = Pnpm.install({
	name: "//pnpm",
	group: "pnpm",
	root: "examples/pnpm",
	node: Build.ready("node.lock"),
	config: ["pnpm-workspace.yaml"],
	sources: [],
	scripts: ["build"],
	outputs: ["dist"],
	env: [],
}).and_then(|workspace| Pnpm.run(workspace, { name: "//pnpm:start", group: "pnpm", member: ".", args: ["--silent", "start"], modules: Shared, sources: [], inputs: [], outputs: [] }))

# Six's own packages, whose releases a solver in Roc chooses.
welcome = Package.resolve({ sources: [Here(Packages.all)], needs: [Package.require("welcome", "^1.0.0")] }).and_then(|resolved| Package.build(resolved, "welcome"))

sources = |paths| paths.map(|path| Build.source(path, path))

platform_files = sources(["platform/main.roc", "platform/Build.roc", "platform/Cargo.roc", "platform/Ci.roc", "platform/Elm.roc", "platform/Host.roc", "platform/Node.roc", "platform/NodeReleases.roc", "platform/Oils.roc", "platform/Package.roc", "platform/Plan.roc", "platform/Pnpm.roc", "platform/Pub.roc", "platform/PubGrub.roc", "platform/Zig.roc", "platform/libc.zig"])

bootstrap = |name, argv, inputs, output| Build.task(
	"//six:${name}",
	"self",
	Run({
		toolchain: "bootstrap.lock",
		argv,
		env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
		inputs,
		outputs: [Build.output(output, output)],
	}),
)

glue = bootstrap("glue", ["/roc", "glue", "/ZigGlue.roc", "/tmp/out", "platform/main.roc"], platform_files, "roc_platform_abi.zig")

# With more than one thread, Zig names constants differently each time.
zig_flags = ["-target", "x86_64-linux-musl", "-mcpu=baseline", "-O", "ReleaseSafe", "-fstrip", "-j1"]

# build-lib embeds a random temporary path in the member name.
host_object = glue.and_then(
	|abi| bootstrap(
		"host-object",
		["/zig", "build-obj", "host.zig", "-fPIC", "-fcompiler-rt", "-femit-bin=/tmp/out/host.o"].concat(zig_flags),
		sources(["host.zig", "cleanup.zig", "engine.zig", "download.zig", "events.zig", "times.zig", "prebuilt.zig", "sigstore.zig", "sigstore_roots.zig"]).concat([Build.artifact(abi, "roc_platform_abi.zig", ".out/roc_platform_abi.zig")]),
		"host.o",
	),
)

host = host_object.and_then(
	|object| bootstrap(
		"host",
		["/zig", "ar", "rcsD", "/tmp/out/libhost.a", "host.o"],
		[Build.artifact(object, "host.o", "host.o")],
		"libhost.a",
	),
)

# Six carries its Roc platform, so that it can build a plan in any repository.
executor = host.and_then(
	|library| bootstrap(
		"executor",
		["/zig", "build-exe", "executor.zig", "-femit-bin=/tmp/out/six"].concat(zig_flags),
		platform_files.append(Build.artifact(library, "libhost.a", "platform/targets/x64musl/libhost.a")).concat(
			sources(["executor.zig", "cleanup.zig", "engine.zig", "download.zig", "events.zig", "times.zig", "view.zig", "live.zig", "remote.zig", "report.zig", "prebuilt.zig", "sigstore.zig", "sigstore_roots.zig", "provision.sh", "bootstrap.lock", "bootstrap-aarch64.lock", "toolchain.lock", "windows-x86_64.lock", "node.lock", "node-glibc.lock", "node-aarch64.lock", "node-glibc-aarch64.lock"]),
		),
		"six",
	),
)

link_inputs = |library| ["x64musl", "x64v1musl"].map(
	|target| {
		dir = "platform/targets/${target}"
		[Build.artifact(library, "libhost.a", "${dir}/libhost.a"), Build.source("${dir}/rcrt1.o", "${dir}/rcrt1.o"), Build.source("${dir}/libc.a", "${dir}/libc.a")]
	},
).join()

configurer = host.and_then(
	|library| bootstrap(
		"configurer",
		["/roc", "build", "plan.roc", "--opt=dev", "--output=/tmp/out/six-configure"],
		platform_files.concat(sources(["plan.roc", "Packages.roc"])).concat(link_inputs(library)),
		"six-configure",
	),
)

plan : Plan
plan = {
	exports: Packages.all,
	outputs: [
		glue,
		host_object,
		host,
		executor,
		configurer,
		generate,
		server,
		Build.target({ name: "//cargo:app", group: "crates", outputs: ["app"] }, crates),
		Build.target({ name: "//interop:report", group: "interop", outputs: ["report"] }, rust_program),
		Build.target({ name: "//interop:count", group: "interop", outputs: ["count"] }, zig_program),
		Build.target({ name: "//pnpm:app", group: "pnpm", outputs: ["log"] }, pnpm_report),
		Build.target({ name: "//packages:app", group: "packages", outputs: ["result"] }, welcome),
		demo("//app:probe", "probe", ["probe"]),
		example("docs", "README.md", []),
		example("test", "test.txt", [Build.source("demo/src/message.txt", "message.txt")]),
	],
}
