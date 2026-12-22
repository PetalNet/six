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

	## What to build from a Cargo workspace. `sources` holds the member
	## directories, or files within them. `name` prefixes the planning task.
	Workspace : { name : Str, root : Str, sources : List(Str), member : Str, binary : Str, features : List(Str) }

	## A crate as Cargo plans to compile it.
	Unit : {
		member : Str,
		version : Str,
		kind : [Lib, Bin],
		features : List(Str),

		## The file that `compile` gives as an output.
		output : Str,
		rustc : Rustc,

		## Every library the crate links, directly or not.
		libraries : List(Rustc),
	}
	Rustc : { name : Str, action : Build.Action }

	## Cargo's plan for one binary, `root`, and everything it links.
	UnitGraph : { units : List(Unit), root : Unit }

	## Asks Cargo how it would build the workspace's binary, after downloading
	## the crates.io packages that Cargo.lock pins. No crate may have a build
	## script or procedural macros.
	unit_graph : Workspace -> Build(UnitGraph)
	unit_graph = |workspace| Build.read_source("${workspace.root}/Cargo.lock", locked).and_then(
		|pins| Build.all(pins.map(download)).and_then(
			|_| Build.task("${workspace.name}:plan", "cargo", plan_action(workspace, pins)),
		),
	).and_then(|planned| Build.read(planned, "units.json", |json| parse_units(workspace, json))).with_origins([crates_io])

	## Compiles a crate and the libraries it links, each as a cached action.
	compile : Unit -> Build(Build.Built)
	compile = |unit| Build.all(unit.libraries.map(run_rustc)).and_then(|_| run_rustc(unit.rustc))
}

toolchain = "toolchain.lock"

cargo = "/usr/local/bin/cargo"

linker = "linker=/usr/local/lib/rustlib/x86_64-unknown-linux-musl/bin/rust-lld"

cargo_env = [
	{ name: "HOME", value: "/tmp" },
	{ name: "PATH", value: "/usr/local/bin" },
	{ name: "CARGO_HOME", value: "/tmp/cargo" },
	{ name: "CARGO_TARGET_DIR", value: "/tmp/out/target" },
	{ name: "RUSTFLAGS", value: "-C ${linker}" },
]

manifests = |root, sources| ["Cargo.toml", "Cargo.lock"].concat(sources).map(|path| Build.source("${root}/${path}", path))

command = |root, sources, inputs, args, outputs, extra_env| Run({
	toolchain,
	argv: [cargo].concat(args),
	env: cargo_env.concat(extra_env),
	inputs: manifests(root, sources).concat(inputs),
	outputs,
})

## A crates.io package that Cargo.lock pins.
Pin : { member : Str, version : Str, checksum : Str }

crates_io = "https://static.crates.io"

registry = "registry+https://github.com/rust-lang/crates.io-index"

## Cargo reads the downloaded crates as if `cargo vendor` had written them.
replace_registry = ["--config", "source.crates-io.replace-with=\"six\"", "--config", "source.six.directory=\"vendor\""]

## Reads the packages Cargo wrote to Cargo.lock, except the workspace's own.
locked : Str -> Try(List(Pin), Str)
locked = |lock| lock.replace_each("\r\n", "\n").split_on("[[package]]").drop_first(1).fold_try(
	[],
	|pins, entry| {
		field = |key| {
			line = entry.split_on("\n").find_first(|text| text.starts_with("${key} = \""))?
			Ok(line.drop_prefix("${key} = \"").drop_suffix("\""))
		}
		match (field("name"), field("version"), field("source"), field("checksum")) {
			(Ok(_), Ok(_), Err(_), _) => Ok(pins)
			(Ok(member), Ok(version), Ok(source), Ok(checksum)) if source == registry => Ok(pins.append({ member, version, checksum }))
			(Ok(member), _, _, _) => Err("Cargo.lock: ${member} is not a crates.io package with a checksum")
			_ => Err("Cargo.lock has a package without a name")
		}
	},
)

download : Pin -> Build(Build.Built)
download = |{ member, version, checksum }| Build.fetch({
	name: download_name(member, version),
	group: "cargo",
	url: "${crates_io}/crates/${member}/${member}-${version.replace_each("+", "%2B")}.crate",
	sha256: checksum,
	unpack: TarGz({ strip: 1 }),
})

download_name : Str, Str -> Str
download_name = |member, version| "//crates.io:${member}@${version}"

vendored : Pin -> List(Build.Input)
vendored = |pin| {
	directory = "vendor/${pin.member}-${pin.version}"
	[
		Artifact({ producer: download_name(pin.member, pin.version), output: "source", path: directory }),
		Build.text("{\"files\":{},\"package\":\"${pin.checksum}\"}", "${directory}/.cargo-checksum.json"),
	]
}

plan_action : Cargo.Workspace, List(Pin) -> Build.Action
plan_action = |workspace, pins| {
	features = if (workspace.features.is_empty()) [] else ["--features", Str.join_with(workspace.features, ",")]
	Capture({
		toolchain,
		argv: [cargo, "build", "--unit-graph", "-Zunstable-options", "--offline", "--locked", "--release", "--package", workspace.member, "--bin", workspace.binary].concat(features).concat(if (pins.is_empty()) [] else replace_registry),
		# The toolchain is pinned, so its unstable plan format is too.
		env: cargo_env.append({ name: "RUSTC_BOOTSTRAP", value: "1" }),
		inputs: manifests(workspace.root, workspace.sources).concat(pins.map(vendored).join()),
		output: "units.json",
	})
}

run_rustc : Cargo.Rustc -> Build(Build.Built)
run_rustc = |{ name, action }| Build.task(name, "cargo", action)

## The part of `cargo build --unit-graph` that decides how rustc runs.
Planned : {
	pkg_id : Str,
	mode : Str,
	target : { name : Str, kind : List(Str), src_path : Str, edition : Str },
	profile : {
		opt_level : Str,
		lto : Str,
		codegen_units : Try(U32, [Null]),
		debuginfo : Try(U32, [Null]),
		debug_assertions : Bool,
		overflow_checks : Bool,
		panic : Str,
		strip : Str,
	},
	features : List(Str),
	dependencies : List({ index : U64, extern_crate_name : Str }),
}

Crate : { member : Str, version : Str, directory : Str, name : Str, kind : [Lib, Bin], from : [Checkout, Registry], output : Str }

parse_units : Cargo.Workspace, Str -> Try(Cargo.UnitGraph, Str)
parse_units = |workspace, json| {
	plan : { units : List(Planned), roots : List(U64) }
	plan = Json.parse(json).map_err(|_| "cannot read Cargo's unit graph")?
	crates = plan.units.map_try(describe)?
	links = plan.units.map_try(|unit| Ok(reachable(plan.units, { order: [], seen: Set.empty() }, unit)?.order))?
	commands = plan.units.map_with_index(|unit, i| (unit, i)).map_try(|(unit, i)| rustc(workspace, crates, at(links, i)?, unit, at(crates, i)?))?
	units = plan.units.map_with_index(|unit, i| (unit, i)).map_try(
		|(unit, i)| {
			crate = at(crates, i)?
			Ok({
				member: crate.member,
				version: crate.version,
				kind: crate.kind,
				features: unit.features,
				output: crate.output,
				rustc: at(commands, i)?,
				libraries: at(links, i)?.map_try(|link| at(commands, link))?,
			})
		},
	)?
	match plan.roots {
		[root] => Ok({ units, root: at(units, root)? })
		_ => Err("Cargo planned ${plan.roots.len().to_str()} root units instead of one binary")
	}
}

at : List(a), U64 -> Try(a, Str)
at = |list, i| list.get(i).map_err(|_| "Cargo's unit graph names a missing unit")

## Finds a unit's sources, or explains why rustc alone cannot build it.
describe : Planned -> Try(Crate, Str)
describe = |unit| {
	name = unit.target.name.replace_each("-", "_")
	reject = |reason| Err("${unit.pkg_id}: ${reason}")
	workspace = "(path+file:///tmp/work"
	match unit.pkg_id.split_on(" ") {
		[member, version, location] =>
			if !location.starts_with(workspace) and location != "(${registry})" {
				reject("only workspace and crates.io crates are supported")
			} else if unit.mode != "build" {
				reject("build scripts are not supported")
			} else if unit.profile.lto != "false" {
				reject("link-time optimization is not supported")
			} else {
				(from, directory) = if location.starts_with(workspace) {
					(Checkout, location.drop_prefix(workspace).drop_prefix("/").drop_suffix(")"))
				} else {
					(Registry, "vendor/${member}-${version}")
				}
				match unit.target.kind {
					["lib"] | ["rlib"] => Ok({ member, version, directory, name, from, kind: Lib, output: "lib${name}-${version}.rlib" })
					["bin"] => Ok({ member, version, directory, name, from, kind: Bin, output: unit.target.name })
					_ => reject("${Str.join_with(unit.target.kind, ", ")} targets are not supported")
				}
			}
		_ => reject("unknown package ID")
	}
}

rustc : Cargo.Workspace, List(Crate), List(U64), Planned, Crate -> Try(Cargo.Rustc, Str)
rustc = |workspace, crates, links, unit, crate| {
	externs = unit.dependencies.map_try(
		|dependency| {
			library = at(crates, dependency.index)?
			Ok(["--extern", "${dependency.extern_crate_name}=deps/${library.output}"])
		},
	)?.join()
	libraries = links.map_try(
		|i| {
			library = at(crates, i)?
			Ok(Artifact({ producer: task_name(library), output: library.output, path: "deps/${library.output}" }))
		},
	)?
	# Like Cargo, do not let a dependency's lints fail or clutter the build.
	lints = if (crate.from == Registry) ["--cap-lints", "allow"] else []
	listed = workspace.sources.keep_if(|path| crate.directory.is_empty() or path.starts_with("${crate.directory}/"))
	sources = match crate.from {
		Registry => [Artifact({ producer: download_name(crate.member, crate.version), output: "source", path: crate.directory })]
		Checkout => (if (listed.is_empty()) [crate.directory] else listed).map(|path| Build.source("${workspace.root}/${path}", path))
	}
	profile = unit.profile
	codegen = [
		linker,
		"metadata=${crate.member}-${crate.version}",
		"opt-level=${profile.opt_level}",
		"debug-assertions=${switch(profile.debug_assertions)}",
		"overflow-checks=${switch(profile.overflow_checks)}",
		"panic=${profile.panic}",
		"strip=${profile.strip}",
	].concat(number("codegen-units", profile.codegen_units)).concat(number("debuginfo", profile.debuginfo))
	Ok({
		name: task_name(crate),
		action: Run({
			toolchain,
			argv: [
				"/usr/local/bin/rustc",
				"--crate-name",
				crate.name,
				"--edition",
				unit.target.edition,
				"--crate-type",
				match crate.kind {
					Lib => "lib"
					Bin => "bin"
				},
				"--emit=link",
				"-Ldependency=deps",
			].concat(codegen.map(|option| "-C${option}")).concat(unit.features.map(|feature| ["--cfg", "feature=\"${feature}\""]).join()).concat(externs).concat(lints).concat(["-o", Build.output_path(crate.output), unit.target.src_path.drop_prefix(Build.input_path(""))]),
			env: [
				{ name: "HOME", value: "/tmp" },
				{ name: "PATH", value: "/usr/local/bin" },
				{ name: "CARGO_CRATE_NAME", value: crate.name },
				{ name: "CARGO_MANIFEST_DIR", value: Build.input_path(crate.directory) },
				{ name: "CARGO_PKG_NAME", value: crate.member },
				{ name: "CARGO_PKG_VERSION", value: crate.version },
			],
			inputs: sources.concat(libraries),
			outputs: [Build.output(crate.output, crate.output)],
		}),
	})
}

task_name : Crate -> Str
task_name = |crate| match crate.kind {
	Lib => "//cargo:${crate.member}@${crate.version}"
	Bin => "//cargo:${crate.member}@${crate.version}/${crate.output}"
}

switch : Bool -> Str
switch = |on| if (on) "on" else "off"

number : Str, Try(U32, [Null]) -> List(Str)
number = |option, value| match value {
	Ok(n) => ["${option}=${n.to_str()}"]
	Err(Null) => []
}

Reached : { order : List(U64), seen : Set(U64) }

## Every library a unit links, directly or not. rustc looks them all up.
reachable : List(Planned), Reached, Planned -> Try(Reached, Str)
reachable = |units, start, unit| unit.dependencies.fold_try(
	start,
	|state, { index, .. }| if state.seen.contains(index) {
		Ok(state)
	} else {
		reachable(units, { order: state.order.append(index), seen: state.seen.insert(index) }, at(units, index)?)
	},
)
