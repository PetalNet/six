# Throwaway typed action frontend. Effects occur only when printing the pure plan.
app [main!] { pf: platform ".platform/main.roc", roc: "nightly-2026-09-12-220fd47" }

import pf.Stdout

task = |name, group, deps, action| {
	name, group, deps, action,
	build: "linux-x86_64", host: "linux-x86_64", target: "linux-x86_64",
}

# Cargo is an adapter here, not a special case in the Zig executor.
cargo = |args, inputs, outputs, extra_env| Run({
	toolchain: "toolchain.lock",
	argv: ["/usr/local/bin/cargo"].concat(args),
	env: [
		{ name: "HOME", value: "/tmp" },
		{ name: "PATH", value: "/usr/local/bin" },
		{ name: "CARGO_HOME", value: "/tmp/cargo" },
		{ name: "CARGO_TARGET_DIR", value: "/tmp/out/target" },
		{ name: "RUSTFLAGS", value: "-C linker=/usr/local/lib/rustlib/x86_64-unknown-linux-musl/bin/rust-lld" },
	].concat(extra_env),
	inputs, outputs,
})

generate = task("//app:generate", "internal", [], cargo(
	["run", "--offline", "--locked", "--release", "--", "template.txt", "/tmp/out/message.txt"],
	[
		Source("generator/Cargo.toml", "Cargo.toml"),
		Source("generator/Cargo.lock", "Cargo.lock"),
		Source("generator/src/main.rs", "src/main.rs"),
		Source("demo/src/message.txt", "template.txt"),
	],
	[{ name: "message", path: "message.txt" }],
	[],
))

sources = [
	Source("demo/Cargo.toml", "Cargo.toml"),
	Source("demo/Cargo.lock", "Cargo.lock"),
	Source("demo/build.rs", "build.rs"),
	Source("demo/src/main.rs", "src/main.rs"),
	Artifact(generate.name, "message", "generated/message.txt"),
]

generated_env = [{ name: "SIX_GENERATED_MESSAGE", value: "/tmp/work/generated/message.txt" }]

server = task("//app:server", "runtime", [generate.name], cargo(
	["build", "--offline", "--locked", "--release"], sources,
	[{ name: "six-demo", path: "target/release/six-demo" }],
	generated_env,
))

plan = || [
	generate,
	server,
	task("//app:probe", "probe", [generate.name], cargo(
		["build", "--offline", "--locked", "--release", "--features", "probe"], sources,
		[{ name: "six-demo", path: "target/release/six-demo" }],
		generated_env,
	)),
	task("//tools:docgen", "docs", [], Aggregate),
	task("//app:docs", "docs", [server.name, "//tools:docgen"], Aggregate),
	task("//app:test", "test", [server.name], Aggregate),
]

# These fixed example strings need no JSON escaping; a general frontend needs
# a proper encoder and source spans. Tags keep invalid input combinations out
# of the Roc interface; JSON is just the subprocess wire format.
quote = |value| "\"${value}\""
strings = |values| values.map(quote) |> Str.join_with(",")
encode_input = |input| match input {
	Source(source, path) => "{\"source\":${quote(source)},\"path\":${quote(path)}}"
	Artifact(producer, output, path) => "{\"producer\":${quote(producer)},\"output\":${quote(output)},\"path\":${quote(path)}}"
}
encode_action = |action| match action {
	Aggregate => "null"
	Run(spec) => {
		inputs = spec.inputs.map(encode_input) |> Str.join_with(",")
		env = spec.env.map(|entry| "{\"name\":${quote(entry.name)},\"value\":${quote(entry.value)}}") |> Str.join_with(",")
		outputs = spec.outputs.map(|output| "{\"name\":${quote(output.name)},\"path\":${quote(output.path)}}") |> Str.join_with(",")
		"{\"toolchain\":${quote(spec.toolchain)},\"argv\":[${strings(spec.argv)}],\"env\":[${env}],\"inputs\":[${inputs}],\"outputs\":[${outputs}]}"
	}
}
encode = |item| "{\"name\":${quote(item.name)},\"group\":${quote(item.group)},\"build\":${quote(item.build)},\"host\":${quote(item.host)},\"target\":${quote(item.target)},\"deps\":[${strings(item.deps)}],\"action\":${encode_action(item.action)}}"

main! : List(Str) => Try({}, [Exit(I32), StdoutErr(Str), ..])
main! = |_args| {
	items = plan().map(encode) |> Str.join_with(",")
	Stdout.line!("{\"version\":2,\"tasks\":[${items}]}")?
	Ok({})
}
