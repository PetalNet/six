import Build

## Cargo's command, environment, and output conventions live here, not in apps.
Cargo := [].{
	run : { root : Str, sources : List(Str), inputs : List(Build.Input), args : List(Str), outputs : List(Build.Output) } -> Build.Action
	run = |spec| command(
		spec.root,
		spec.sources,
		spec.inputs,
		["run", "--offline", "--locked", "--release", "--"].concat(spec.args),
		spec.outputs,
		[],
	)

	binary : { root : Str, sources : List(Str), inputs : List(Build.Input), env : List(Build.Env), features : List(Str), binary : Str } -> Build.Action
	binary = |spec| {
		features = if (spec.features.is_empty()) [] else ["--features", Str.join_with(spec.features, ",")]
		command(
			spec.root,
			spec.sources,
			spec.inputs,
			["build", "--offline", "--locked", "--release"].concat(features),
			[Build.output(spec.binary, "target/release/${spec.binary}")],
			spec.env,
		)
	}
}

command = |root, sources, inputs, args, outputs, extra_env| Run({
	toolchain: "toolchain.lock",
	argv: ["/usr/local/bin/cargo"].concat(args),
	env: [
		{ name: "HOME", value: "/tmp" },
		{ name: "PATH", value: "/usr/local/bin" },
		{ name: "CARGO_HOME", value: "/tmp/cargo" },
		{ name: "CARGO_TARGET_DIR", value: "/tmp/out/target" },
		{ name: "RUSTFLAGS", value: "-C linker=/usr/local/lib/rustlib/x86_64-unknown-linux-musl/bin/rust-lld" },
	].concat(extra_env),
	inputs: ["Cargo.toml", "Cargo.lock"].concat(sources).map(|path| Build.source("${root}/${path}", path)).concat(inputs),
	outputs,
})
