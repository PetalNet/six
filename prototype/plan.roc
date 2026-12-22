# Pure application configuration. The platform owns the host and execution.
app [plan] { pf: platform "platform/main.roc", roc: "0.1.0" }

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

example = |group, report, inputs| Build.task(
	"//app:${group}",
	group,
	Cargo.run({
		root: "generator",
		sources: [],
		inputs: [Build.source("demo/example.rs", "src/main.rs"), Build.artifact(server, "six-demo", "six-demo")].concat(inputs),
		args: [group, Build.output_path(report)],
		outputs: [Build.output(report, report)],
	}),
)

sources = |paths| paths.map(|path| Build.source(path, path))

platform_files = sources(["platform/main.roc", "platform/Build.roc", "platform/Cargo.roc", "platform/Host.roc"])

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

zig_flags = ["-target", "x86_64-linux-musl", "-mcpu=baseline", "-O", "ReleaseSafe", "-fstrip"]

# build-lib embeds a random temporary path in the member name.
host_object = bootstrap(
	"host-object",
	["/zig", "build-obj", "host.zig", "-fPIC", "-fcompiler-rt", "-femit-bin=/tmp/out/host.o"].concat(zig_flags),
	sources(["host.zig", "engine.zig"]).concat([Build.artifact(glue, "roc_platform_abi.zig", ".out/roc_platform_abi.zig")]),
	"host.o",
)

host = bootstrap(
	"host",
	["/zig", "ar", "rcsD", "/tmp/out/libhost.a", "host.o"],
	[Build.artifact(host_object, "host.o", "host.o")],
	"libhost.a",
)

executor = bootstrap(
	"executor",
	["/zig", "build-exe", "executor.zig", "-femit-bin=/tmp/out/six"].concat(zig_flags),
	sources(["executor.zig", "engine.zig", "packages.zig", "download.zig", "pnpm.zig", "patch.zig", "packlist.zig", "provision.sh", "bootstrap.lock", "bootstrap-aarch64.lock", "bootstrap-riscv64.lock", "node.lock", "node-glibc.lock", "node-aarch64.lock", "node-glibc-aarch64.lock"]),
	"six",
)

link_inputs = ["x64musl", "x64v1musl"].map(
	|target| {
		dir = "platform/targets/${target}"
		[Build.artifact(host, "libhost.a", "${dir}/libhost.a"), Build.source("${dir}/rcrt1.o", "${dir}/rcrt1.o"), Build.source("${dir}/libc.a", "${dir}/libc.a")]
	},
).join()

configurer = bootstrap(
	"configurer",
	["/roc", "build", "plan.roc", "--output=/tmp/out/six-configure"],
	platform_files.concat(sources(["plan.roc"])).concat(link_inputs),
	"six-configure",
)

plan = [
	glue,
	host_object,
	host,
	executor,
	configurer,
	generate,
	server,
	Build.task("//app:probe", "probe", server_action(["probe"])),
	example("docs", "README.md", []),
	example("test", "test.txt", [Build.source("demo/src/message.txt", "message.txt")]),
]
