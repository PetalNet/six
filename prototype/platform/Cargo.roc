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

	## A step that Cargo plans: compiling a crate, or running a build script.
	Unit : {
		member : Str,
		version : Str,
		kind : [Lib, StaticLib, Bin, ProcMacro, BuildScript, BuildScriptRun],
		features : List(Str),

		## What `compile` gives as an output.
		output : Str,
		build : Build(Build.Built),
		link : (List(Linked) -> Build(Build.Built)),
	}

	## A static library that some task built, in any language, such as `libadd.a`.
	Linked : { built : Build.Built, output : Str }

	## Cargo's plan for one binary or static library, `root`, and everything it links.
	UnitGraph : { units : List(Unit), root : Unit }

	## Asks Cargo how it would build the workspace's binary, after downloading
	## the crates.io packages that Cargo.lock pins.
	unit_graph : Workspace -> Build(UnitGraph)
	unit_graph = |workspace| plan_units(workspace, ["--bin", workspace.binary])

	## Like `unit_graph`, but for the member's library, which must have the crate
	## type `staticlib`. Programs in other languages can link the result.
	library_graph : { name : Str, root : Str, sources : List(Str), member : Str, features : List(Str) } -> Build(UnitGraph)
	library_graph = |{ name, root, sources, member, features }| plan_units({ name, root, sources, member, features, binary: "" }, ["--lib"])

	## Performs a unit and what it needs, each as a cached action.
	compile : Unit -> Build(Build.Built)
	compile = |unit| unit.build

	## Like `compile`, but also links `libraries` into the unit itself.
	link : Unit, List(Linked) -> Build(Build.Built)
	link = |unit, libraries| (unit.link)(libraries)
}

plan_units : Cargo.Workspace, List(Str) -> Build(Cargo.UnitGraph)
plan_units = |workspace, selection| Build.read_source("${workspace.root}/Cargo.lock", locked).and_then(
	|pins| Build.all(pins.map(download)).and_then(
		|_| Build.all([
			Build.task("${workspace.name}:plan", "cargo", plan_action(workspace, selection, pins)),
			Build.task("${workspace.name}:metadata", "cargo", metadata_action(workspace, pins)),
			Build.task("//cargo:cfg", "cargo", Capture({ toolchain, argv: [rustc_path, "--print", "cfg"], env: tool_env, inputs: [], output: "cfg" })),
		]),
	),
).and_then(
	|built| match built {
		[plan, metadata, cfg] => Build.all([contents(plan, "units.json"), contents(metadata, "metadata.json"), contents(cfg, "cfg")])
		_ => Build.fail("Cargo's plan is incomplete")
	},
).and_then(
	|texts| match texts {
		[units, metadata, cfg] => match parse_units(workspace, units, metadata, cfg) {
			Ok(graph) => Build.ready(graph)
			Err(message) => Build.fail(message)
		}
		_ => Build.fail("Cargo's plan is incomplete")
	},
).with_origins([crates_io])

contents : Build.Built, Str -> Build(Str)
contents = |built, name| Build.read(built, name, |text| Ok(text))

toolchain = "toolchain.lock"

cargo = "/usr/local/bin/cargo"

rustc_path = "/usr/local/bin/rustc"

triple = "x86_64-unknown-linux-musl"

tool_env = [{ name: "HOME", value: "/tmp" }, { name: "PATH", value: "/usr/local/bin" }]

script_env = [{ name: "HOME", value: "/tmp" }, { name: "PATH", value: "${Build.input_path("build/tools")}:/usr/local/bin:/usr/bin:/bin" }, { name: "ZIG_LIB_DIR", value: "/lib" }]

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
	digest: Sha256(checksum),
	unpack: TarGz({ strip: 1 }),
})

download_name : Str, Str -> Str
download_name = |member, version| "//crates.io:${member}@${version}"

vendored : Pin -> List(Build.Input)
vendored = |pin| {
	directory = "vendor/${pin.member}-${pin.version}"
	[
		Artifact({ producer: download_name(pin.member, pin.version), output: "source", path: directory, overlay: Bool.False }),
		Build.text("{\"files\":{},\"package\":\"${pin.checksum}\"}", "${directory}/.cargo-checksum.json"),
	]
}

plan_action : Cargo.Workspace, List(Str), List(Pin) -> Build.Action
plan_action = |workspace, selection, pins| {
	features = if (workspace.features.is_empty()) [] else ["--features", Str.join_with(workspace.features, ",")]
	Capture({
		toolchain,
		argv: [cargo, "build", "--unit-graph", "-Zunstable-options", "--offline", "--locked", "--release", "--package", workspace.member].concat(selection).concat(features).concat(if (pins.is_empty()) [] else replace_registry),
		# The toolchain is pinned, so its unstable plan format is too.
		env: cargo_env.append({ name: "RUSTC_BOOTSTRAP", value: "1" }),
		inputs: manifests(workspace.root, workspace.sources).concat(pins.map(vendored).join()),
		output: "units.json",
	})
}

## What crates can ask Cargo about their package, such as its description.
metadata_action : Cargo.Workspace, List(Pin) -> Build.Action
metadata_action = |workspace, pins| Capture({
	toolchain,
	argv: [cargo, "metadata", "--format-version", "1", "--offline", "--locked"].concat(if (pins.is_empty()) [] else replace_registry),
	env: cargo_env,
	inputs: manifests(workspace.root, workspace.sources).concat(pins.map(vendored).join()),
	output: "metadata.json",
})

## The part of `cargo build --unit-graph` that decides how rustc runs.
Planned : {
	pkg_id : Str,
	mode : Str,
	target : { name : Str, kind : List(Str), src_path : Str, edition : Str },
	profile : {
		opt_level : Str,
		lto : Str,
		codegen_units : Try(U32, [Null]),
		debuginfo : Str,
		debug_assertions : Bool,
		overflow_checks : Bool,
		panic : Str,
		strip : Str,
	},
	features : List(Str),
	dependencies : List({ index : U64, extern_crate_name : Str }),
}

Nullable : Try(Str, [Null])

Package : {
	id : Str,
	name : Str,
	version : Str,
	manifest_path : Str,
	source : Nullable,
	readme : Nullable,
	authors : List(Str),
	description : Nullable,
	homepage : Nullable,
	repository : Nullable,
	license : Nullable,
	license_file : Nullable,
	rust_version : Nullable,
	links : Nullable,
	builds : List({ kind : List(Str) }),
}

Kind : [Lib, StaticLib, Bin, ProcMacro, BuildScript, BuildScriptRun]

Crate : {
	member : Str,
	version : Str,
	directory : Str,
	name : Str,
	kind : Kind,
	from : [Checkout, Registry],
	output : Str,
	task : Str,
	sources : List(Build.Input),
	unit : Planned,
	package_info : Package,
}

parse_units : Cargo.Workspace, Str, Str, Str -> Try(Cargo.UnitGraph, Str)
parse_units = |workspace, units_json, metadata_json, cfg| {
	plan : { units : List(Planned), roots : List(U64) }
	plan = Json.parse(plain_profiles(units_json)).map_err(|_| "cannot read Cargo's unit graph")?
	# Roc reserves the names of these two fields.
	metadata : { crates : List(Package) }
	metadata = Json.parse(metadata_json.replace_each("\"packages\":", "\"crates\":").replace_each("\"targets\":", "\"builds\":")).map_err(|_| "cannot read Cargo's metadata")?
	infos = Dict.from_list(metadata.crates.map(|info| (info.id, info)))
	root = match plan.roots {
		[only] => only
		_ => {
			return Err("Cargo planned ${plan.roots.len().to_str()} root units instead of one")
		}
	}
	targeted = for_target(plan.units, Set.empty(), root)?
	crates = plan.units.map_with_index(|unit, i| (unit, i)).map_try(
		|(unit, i)| {
			info = infos.get(unit.pkg_id).map_err(|_| "Cargo's metadata lacks ${unit.pkg_id}")?
			describe(workspace, unit, info, targeted.contains(i), i == root)
		},
	)?
	context = { crates, cfg: script_cfg(cfg) }
	builds = crates.map_with_index(|_, i| i).fold_try(Dict.empty(), |done, i| assemble(context, done, i))?
	units = crates.map_with_index(|crate, i| (crate, i)).map_try(
		|(crate, i)| Ok({
			member: crate.member,
			version: crate.version,
			kind: crate.kind,
			features: crate.unit.features,
			output: crate.output,
			build: at_build(builds, i)?.build,
			link: at_build(builds, i)?.link,
		}),
	)?
	Ok({ units, root: at(units, root)? })
}

## Cargo writes these two settings as numbers, names or objects. rustc takes them
## all as text.
plain_profiles : Str -> Str
plain_profiles = |json| ["0", "1", "2"].fold(
	json.replace_each("\"strip\":{\"deferred\":\"None\"}", "\"strip\":\"none\"").replace_each("\"strip\":{\"resolved\":\"None\"}", "\"strip\":\"none\""),
	|text, level| text.replace_each("\"debuginfo\":${level},", "\"debuginfo\":\"${level}\","),
).replace_each("\"strip\":{\"resolved\":{\"Named\":\"debuginfo\"}}", "\"strip\":\"debuginfo\"").replace_each("\"strip\":{\"resolved\":{\"Named\":\"symbols\"}}", "\"strip\":\"symbols\"")

at_build : Builds, U64 -> Try(Assembled, Str)
at_build = |builds, i| builds.get(i).map_err(|_| "Cargo's unit graph names a missing unit")

at : List(a), U64 -> Try(a, Str)
at = |list, i| list.get(i).map_err(|_| "Cargo's unit graph names a missing unit")

is_macro = |unit| unit.target.kind == ["proc-macro"]

is_script = |unit| unit.target.kind == ["custom-build"]

is_run = |unit| unit.mode == "run-custom-build"

## The units that end up in the binary, their scripts, and the macros they
## use. The rest only helps to build those, perhaps with other features.
for_target : List(Planned), Set(U64), U64 -> Try(Set(U64), Str)
for_target = |units, seen, i| if seen.contains(i) {
	Ok(seen)
} else {
	unit = at(units, i)?
	next = seen.insert(i)
	if is_macro(unit) or (is_script(unit) and !is_run(unit)) {
		Ok(next)
	} else {
		unit.dependencies.fold_try(next, |state, { index, .. }| for_target(units, state, index))
	}
}

## Finds a unit's sources, or explains why Six cannot build it.
describe : Cargo.Workspace, Planned, Package, Bool, Bool -> Try(Crate, Str)
describe = |workspace, unit, package_info, targeted, is_root| {
	name = unit.target.name.replace_each("-", "_")
	{ name: member, version, manifest_path, source, .. } = package_info
	reject = |reason| Err("${member} ${version}: ${reason}")
	from = match source {
		Err(_) => Checkout
		Ok(url) if url == registry => Registry
		Ok(_) => {
			return reject("only workspace and crates.io crates are supported")
		}
	}
	if unit.profile.lto != "false" {
		return reject("link-time optimization is not supported")
	}
	directory = manifest_path.drop_prefix(Build.input_path("")).drop_suffix("Cargo.toml").drop_suffix("/")
	base = "${if (targeted) "//cargo:" else "//cargo:host:"}${member}@${version}"
	(kind, output, task) = match (unit.mode, unit.target.kind) {
		("run-custom-build", _) => (BuildScriptRun, "out", "${base}/build-script-run")
		("build", ["custom-build"]) => (BuildScript, "build-script", "${base}/build-script")
		("build", ["proc-macro"]) => (ProcMacro, "lib${name}-${version}.so", base)
		("build", kinds) if is_root and kinds.contains("staticlib") => (StaticLib, "lib${name}.a", "${base}/lib${name}.a")
		("build", _) if is_root and unit.target.kind != ["bin"] => {
			return reject("the library needs the crate type staticlib")
		}
		("build", ["lib"]) => (Lib, "lib${name}-${version}.rlib", base)
		("build", ["rlib"]) => (Lib, "lib${name}-${version}.rlib", base)
		("build", ["bin"]) => (Bin, unit.target.name, "${base}/${unit.target.name}")
		_ => {
			return reject("${Str.join_with(unit.target.kind, ", ")} targets are not supported")
		}
	}
	listed = workspace.sources.keep_if(|path| directory.is_empty() or path.starts_with("${directory}/"))
	sources = match from {
		Registry => [Artifact({ producer: download_name(member, version), output: "source", path: directory, overlay: Bool.False })]
		Checkout => (if (listed.is_empty()) [directory] else listed).map(|path| Build.source("${workspace.root}/${path}", path))
	}
	Ok({ member, version, directory, name, from, kind, output, task, sources, unit, package_info })
}

Context : { crates : List(Crate), cfg : List(Build.Env) }

Assembled : { build : Build(Build.Built), link : (List(Cargo.Linked) -> Build(Build.Built)) }

Builds : Dict(U64, Assembled)

## Adds a unit's build after those of its dependencies.
assemble : Context, Builds, U64 -> Try(Builds, Str)
assemble = |context, start, i| if start.contains(i) {
	Ok(start)
} else {
	crate = at(context.crates, i)?
	needs = crate.unit.dependencies.map(|dependency| dependency.index)
	done = needs.fold_try(start, |state, need| assemble(context, state, need))?
	built = needs.map_try(|need| done.get(need).map_err(|_| "Cargo's unit graph has a cycle"))?
	runs = needs.map_try(|need| at(context.crates, need))?.keep_if(|need| need.kind == BuildScriptRun)
	linked = linked_crates(context.crates, { order: [], seen: Set.empty() }, crate)?.order.map_try(|link| at(context.crates, link))?
	externs = crate.unit.dependencies.map_try(|{ index, extern_crate_name }| Ok({ name: extern_crate_name, crate: at(context.crates, index)? }))?.keep_if(|{ crate: library, .. }| library.kind == Lib or library.kind == ProcMacro)
	# Only a unit that links needs the search paths of what it links.
	inherited = if (crate.kind == Lib or crate.kind == BuildScriptRun) [] else linked.map(|library| scripts_of(context.crates, library)).join().keep_if(|run| !runs.contains(run))
	scripts = runs.concat(inherited)
	work = if crate.kind == BuildScriptRun {
		program = at(needs.map_try(|need| at(context.crates, need))?.keep_if(|need| need.kind == BuildScript), 0)?
		|name, told, _| Build.task(name, "cargo", run_script(context.cfg, crate, program, runs, told))
	} else {
		|name, told, libraries| {
			action = with_libraries(rustc(crate, externs, linked, runs, inherited, told), libraries)
			if (told.any(|asked| asked.libraries.contains(cxx_library))) standard_cxx.and_then(|library| Build.task(name, "cargo", with_cxx(action, library))) else Build.task(name, "cargo", action)
		}
	}
	ready = Build.all(built.map(|need| need.build))
	link = |libraries| if scripts.is_empty() {
		ready.and_then(|_| work(crate.task, [], libraries))
	} else {
		# What a script prints decides how rustc runs. The target shares that
		# decision between the crates that depend on this one.
		Build.target(
			{ name: crate.task, group: "cargo", outputs: if (crate.kind == BuildScriptRun) ["out", "directives"] else [crate.output] },
			ready.and_then(|_| Build.all(scripts.map(|run| Build.read({ producer: run.task }, "directives", parse_directives)))).and_then(|told| work("${crate.task}:chosen", told, libraries)),
		)
	}
	Ok(done.insert(i, { build: link([]), link }))
}

## Adds libraries that other tasks built to a rustc command.
with_libraries : Build.Action, List(Cargo.Linked) -> Build.Action
with_libraries = |action, libraries| match action {
	Run(spec) if !libraries.is_empty() => Run({
		..spec,
		argv: spec.argv.append("-Lnative=link").concat(libraries.map(|{ output, .. }| "-lstatic=${output.drop_prefix("lib").drop_suffix(".a")}")),
		inputs: spec.inputs.concat(libraries.map(|{ built, output }| Build.artifact(built, output, "link/${output}"))),
	})
	_ => action
}

## Zig compiles C and C++ for build scripts, which the `cc` crate and others
## find through these variables.
compilers : List(Build.Env)
compilers = [
	{ name: "CC", value: compiler("cc") },
	{ name: "CXX", value: compiler("c++") },
	{ name: "AR", value: compiler("ar") },
	{ name: "CXXSTDLIB", value: cxx_library },
]

compiler : Str -> Str
compiler = |name| Build.input_path("build/tools/${name}")

## Zig names the target in its own way, and refuses the name that Rust uses. It
## would also add checks to unoptimized C that need a library, and debug
## information that nobody asked for, which makes SQLite nine times as large.
## Rust links programs that can load anywhere, so their C must allow it.
compiler_files : List(Build.Input)
compiler_files = ["cc", "c++"].map(
	|name| Build.text(
		Str.join_with(
			[
				"#!/bin/sh",
				"debug=-g0",
				"for arg do",
				"  shift",
				"  case \$arg in --target=*) continue ;; -g*) debug= ;; esac",
				"  set -- \"\$@\" \"\$arg\"",
				"done",
				"exec /zig ${name} -target x86_64-linux-musl -fPIC -fno-sanitize=undefined \$debug \"\$@\"",
				"",
			],
			"\n",
		),
		"build/tools/${name}",
	),
).append(Build.text("#!/bin/sh\nexec /zig ar \"\$@\"\n", "build/tools/ar"))

## The C++ standard library that Zig supplies, with all that it needs in one
## archive, for crates whose scripts compile C++.
cxx_library = "c++"

standard_cxx : Build(Build.Built)
standard_cxx = Build.task(
	"//cargo:libc++",
	"cargo",
	Run({
		toolchain,
		argv: [
			"/bin/sh",
			"-ec",
			Str.join_with(
				[
					"/zig c++ -target x86_64-linux-musl -O2 -s main.cc -o /tmp/main",
					"cd /tmp/.cache/zig/o",
					"printf 'create /tmp/out/libc++.a\\naddlib %s\\naddlib %s\\nsave\\nend\\n' */libc++.a */libc++abi.a | /zig ar -M",
				],
				"\n",
			),
		],
		env: script_env,
		inputs: [Build.text("#include <iostream>\nint main() { std::cout << 1; }\n", "main.cc")],
		outputs: [Build.output("libc++.a", "libc++.a")],
	}),
)

with_cxx : Build.Action, Build.Built -> Build.Action
with_cxx = |action, built| match action {
	Run(spec) => Run({ ..spec, argv: spec.argv.append("-Lnative=cxx"), inputs: spec.inputs.append(Build.artifact(built, "libc++.a", "cxx/libc++.a")) })
	_ => action
}

scripts_of : List(Crate), Crate -> List(Crate)
scripts_of = |crates, crate| crate.unit.dependencies.map(
	|{ index, .. }| match crates.get(index) {
		Ok(need) if need.kind == BuildScriptRun => [need]
		_ => []
	},
).join()

Reached : { order : List(U64), seen : Set(U64) }

## Every library a unit links or expands macros from, directly or not. rustc
## looks them all up. A macro has already linked its own libraries.
linked_crates : List(Crate), Reached, Crate -> Try(Reached, Str)
linked_crates = |crates, start, crate| crate.unit.dependencies.fold_try(
	start,
	|state, { index, .. }| {
		need = at(crates, index)?
		if state.seen.contains(index) or !(need.kind == Lib or need.kind == ProcMacro) {
			Ok(state)
		} else {
			next = { order: state.order.append(index), seen: state.seen.insert(index) }
			if (need.kind == Lib) linked_crates(crates, next, need) else Ok(next)
		}
	},
)

## What Cargo tells rustc and build scripts about a crate's package.
package_env : Crate -> List(Build.Env)
package_env = |crate| {
	info = crate.package_info
	(release, pre) = match crate.version.split_on("+").first() ?? "" {
		plain => match plain.split_first("-") {
			Ok({ before, after }) => (before, after)
			Err(_) => (plain, "")
		}
	}
	number_at = |i| release.split_on(".").get(i) ?? ""
	[
		{ name: "CARGO", value: cargo },
		{ name: "CARGO_MANIFEST_DIR", value: Build.input_path(crate.directory).drop_suffix("/") },
		{ name: "CARGO_MANIFEST_PATH", value: info.manifest_path },
		{ name: "CARGO_PKG_NAME", value: crate.member },
		{ name: "CARGO_PKG_VERSION", value: crate.version },
		{ name: "CARGO_PKG_VERSION_MAJOR", value: number_at(0) },
		{ name: "CARGO_PKG_VERSION_MINOR", value: number_at(1) },
		{ name: "CARGO_PKG_VERSION_PATCH", value: number_at(2) },
		{ name: "CARGO_PKG_VERSION_PRE", value: pre },
		{ name: "CARGO_PKG_AUTHORS", value: Str.join_with(info.authors, ":") },
		{ name: "CARGO_PKG_DESCRIPTION", value: info.description ?? "" },
		{ name: "CARGO_PKG_HOMEPAGE", value: info.homepage ?? "" },
		{ name: "CARGO_PKG_REPOSITORY", value: info.repository ?? "" },
		{ name: "CARGO_PKG_LICENSE", value: info.license ?? "" },
		{ name: "CARGO_PKG_LICENSE_FILE", value: info.license_file ?? "" },
		{ name: "CARGO_PKG_RUST_VERSION", value: info.rust_version ?? "" },
		{ name: "CARGO_PKG_README", value: info.readme ?? "" },
	]
}

## The CARGO_CFG_ variables, from `rustc --print cfg`.
script_cfg : Str -> List(Build.Env)
script_cfg = |printed| {
	pairs = printed.trim().split_on("\n").map(
		|line| match line.split_first("=") {
			Ok({ before, after }) => (before, after.drop_prefix("\"").drop_suffix("\""))
			Err(_) => (line, "")
		},
	).drop_if(|(key, _)| key == "debug_assertions")
	pairs.fold([], |keys, (key, _)| if (keys.contains(key)) keys else keys.append(key)).map(
		|key| {
			name: "CARGO_CFG_${key.with_ascii_uppercased().replace_each("-", "_")}",
			value: Str.join_with(pairs.keep_if(|(other, _)| other == key).map(|(_, value)| value), ","),
		},
	)
}

script_directory : Crate -> Str
script_directory = |crate| "build/${crate.member}-${crate.version}/out"

run_script : List(Build.Env), Crate, Crate, List(Crate), List(Directives) -> Build.Action
run_script = |cfg, crate, program, runs, told| {
	profile = crate.unit.profile
	out = script_directory(crate)
	links = crate.package_info.links.map_ok(|value| [{ name: "CARGO_MANIFEST_LINKS", value }]) ?? []
	# Scripts of packages with `links` pass values to the scripts that depend on them.
	passed = runs.map_with_index(
		|run, i| {
			prefix = "DEP_${env_name(run.package_info.links ?? run.member)}_"
			(told.get(i).map_ok(|{ metadata, .. }| metadata) ?? []).map(|{ name, value }| { name: "${prefix}${env_name(name)}", value })
		},
	).join()
	# Such a value may name a file that the other package came with, as cxx's
	# header does, and not one that its script wrote.
	named = runs.map_with_index(
		|run, i| {
			own = Build.input_path(run.directory)
			written = Build.input_path(script_directory(run))
			tells = (told.get(i).map_ok(|{ metadata, .. }| metadata) ?? []).any(|{ value, .. }| value.replace_each(written, "").contains(own))
			if (tells) run.sources.drop_if(|source| crate.sources.contains(source)) else []
		},
	).join()
	RunIn({
		directory: crate.directory,
		stdout: "directives",
		toolchain,
		argv: ["/bin/sh", "-c", resolving_links, Build.input_path("build/${program.output}")],
		env: script_env.concat(package_env(crate)).concat(compilers).concat([
			{ name: "OUT_DIR", value: Build.input_path(out) },
			{ name: "TARGET", value: triple },
			{ name: "HOST", value: triple },
			{ name: "NUM_JOBS", value: "1" },
			{ name: "OPT_LEVEL", value: profile.opt_level },
			{ name: "DEBUG", value: if (profile.debuginfo == "0") "false" else "true" },
			{ name: "CARGO_CFG_FEATURE", value: Str.join_with(crate.unit.features, ",") },
			{ name: "PROFILE", value: "release" },
			{ name: "RUSTC", value: "rustc" },
			{ name: "RUSTDOC", value: "rustdoc" },
			{ name: "CARGO_ENCODED_RUSTFLAGS", value: "-C\u(1f)${linker}" },
		]).concat(links).concat(cfg).concat(crate.unit.features.map(|feature| { name: "CARGO_FEATURE_${env_name(feature)}", value: "1" })).concat(passed),
		inputs: crate.sources.append(Artifact({ producer: program.task, output: program.output, path: "build/${program.output}", overlay: Bool.False })).concat(named).concat(compiler_files).concat(script_outputs(runs)),
		outputs: [Build.mounted("out", out)],
	})
}

## Runs a build script, then replaces the links in OUT_DIR with what they name.
## cxx links to headers in packages that later actions do not see. A link that
## leads nowhere, or to a directory that holds the link, leaves nothing.
resolving_links : Str
resolving_links = Str.join_with(
	[
		"\"\$0\" || exit",
		"find \"\$OUT_DIR\" -type l | while IFS= read -r link; do",
		"  real=\$(readlink -f \"\$link\")",
		"  rm \"\$link\" || exit",
		"  case \$link in \"\${real%/}\"/*) continue ;; esac",
		"  [ ! -e \"\$real\" ] || cp -rL \"\$real\" \"\$link\" || exit",
		"done",
	],
	"\n",
)

env_name : Str -> Str
env_name = |name| name.with_ascii_uppercased().replace_each("-", "_")

## Scripts print absolute paths into OUT_DIR, so it keeps its place.
script_outputs : List(Crate) -> List(Build.Input)
script_outputs = |runs| runs.map(|run| Artifact({ producer: run.task, output: "out", path: script_directory(run), overlay: Bool.False }))

## What a build script asks of Cargo, in the order it asked.
Directives : {
	flags : List(Str),
	libraries : List(Str),
	searches : List(Str),
	link_args : List({ to : Str, value : Str }),
	env : List(Build.Env),
	metadata : List(Build.Env),
}

parse_directives : Str -> Try(Directives, Str)
parse_directives = |printed| printed.replace_each("\r\n", "\n").split_on("\n").fold_try(
	{ flags: [], libraries: [], searches: [], link_args: [], env: [], metadata: [] },
	|told, line| match (line.starts_with("cargo:"), line.drop_prefix("cargo:").drop_prefix(":").split_first("=")) {
		(True, Ok({ before: key, after })) => {
			value = after.trim()
			match key {
				"rustc-cfg" => Ok({ ..told, flags: told.flags.concat(["--cfg", value]) })
				"rustc-link-lib" => Ok({ ..told, libraries: told.libraries.concat(["-l", value]) })
				"rustc-link-search" => Ok({ ..told, searches: told.searches.concat(["-L", value]) })
				"rustc-flags" => legacy_flags(told, value.split_on(" ").drop_if(|word| word.is_empty()))
				"rustc-env" => match value.split_first("=") {
					Ok({ before, after: setting }) => Ok({ ..told, env: told.env.append({ name: before, value: setting }) })
					Err(_) => Err("a build script printed an invalid ${line}")
				}
				"rustc-link-arg-bin" => match value.split_first("=") {
					Ok({ before, after: arg }) => Ok({ ..told, link_args: told.link_args.append({ to: before, value: arg }) })
					Err(_) => Err("a build script printed an invalid ${line}")
				}
				"rustc-link-arg" => Ok({ ..told, link_args: told.link_args.append({ to: "", value }) })
				"rustc-link-arg-bins" => Ok({ ..told, link_args: told.link_args.append({ to: "", value }) })
				# Six reruns a script when any of its declared inputs change.
				_ if key.starts_with("rerun-if-") or key == "warning" or key == "rustc-check-cfg" => Ok(told)
				"metadata" if line.starts_with("cargo::") => match value.split_first("=") {
					Ok({ before, after: given }) => Ok({ ..told, metadata: told.metadata.append({ name: before, value: given }) })
					Err(_) => Err("a build script printed an invalid ${line}")
				}
				"error" if line.starts_with("cargo::") => Err("a build script failed: ${value}")
				_ if key.starts_with("rustc-link-arg-") or key == "rustc-cdylib-link-arg" => Ok(told)
				_ => Ok({ ..told, metadata: told.metadata.append({ name: key, value }) })
			}
		}
		_ => Ok(told)
	},
)

legacy_flags : Directives, List(Str) -> Try(Directives, Str)
legacy_flags = |told, words| match words {
	[] => Ok(told)
	["-l", name, .. as rest] => legacy_flags({ ..told, libraries: told.libraries.concat(["-l", name]) }, rest)
	["-L", path, .. as rest] => legacy_flags({ ..told, searches: told.searches.concat(["-L", path]) }, rest)
	[word, .. as rest] if word.starts_with("-l") => legacy_flags({ ..told, libraries: told.libraries.concat(["-l", word.drop_prefix("-l")]) }, rest)
	[word, .. as rest] if word.starts_with("-L") => legacy_flags({ ..told, searches: told.searches.concat(["-L", word.drop_prefix("-L")]) }, rest)
	[word, ..] => Err("a build script printed rustc-flags other than -l and -L: ${word}")
}

## `told` holds what the crate's own scripts, `runs`, printed, followed by the
## scripts of the libraries it links.
rustc : Crate, List({ name : Str, crate : Crate }), List(Crate), List(Crate), List(Crate), List(Directives) -> Build.Action
rustc = |crate, externs, linked, runs, inherited, told| {
	unit = crate.unit
	own = told.take_first(runs.len())
	# Like Cargo, do not let a dependency's lints fail or clutter the build. Only
	# Cargo knows which conditions a crate declares, so rustc cannot check them.
	lints = if (crate.from == Registry) ["--cap-lints", "allow"] else ["--allow", "unexpected_cfgs"]
	profile = unit.profile
	codegen = [
		linker,
		"metadata=${crate.member}-${crate.version}",
		"opt-level=${profile.opt_level}",
		"debug-assertions=${switch(profile.debug_assertions)}",
		"overflow-checks=${switch(profile.overflow_checks)}",
		"panic=${profile.panic}",
		"strip=${profile.strip}",
	].append("debuginfo=${profile.debuginfo}").concat(number("codegen-units", profile.codegen_units))
	(crate_type, kind_flags, kind_inputs) = match crate.kind {
		Lib => ("lib", [], [])
		StaticLib => ("staticlib", [], [])
		ProcMacro => ("proc-macro", ["-Cprefer-dynamic", "--extern", "proc_macro", "-Lnative=musl"], shared_musl)
		_ => ("bin", [], [])
	}
	# Cargo links a package's native libraries into its library, if it has one.
	has_library = crate.package_info.builds.any(|{ kind }| kind.any(|name| name == "lib" or name == "rlib" or name == "proc-macro"))
	natives = if (crate.kind == Bin and has_library) [] else own.map(|{ libraries, .. }| libraries).join()
	link_args = if (crate.kind == Lib or crate.kind == StaticLib) [] else own.map(|asked| asked.link_args).join().keep_if(|{ to, .. }| to.is_empty() or to == unit.target.name).map(|{ value, .. }| "-Clink-arg=${value}")
	out_dir = match runs {
		[run, ..] => [{ name: "OUT_DIR", value: Build.input_path(script_directory(run)) }]
		[] => []
	}
	Run({
		toolchain,
		argv: [rustc_path, "--crate-name", crate.name, "--edition", unit.target.edition, "--crate-type", crate_type, "--emit=link", "-Ldependency=deps"].concat(codegen.map(|option| "-C${option}")).concat(kind_flags).concat(unit.features.map(|feature| ["--cfg", "feature=\"${feature}\""]).join()).concat(externs.map(|{ name, crate: library }| ["--extern", "${name}=deps/${library.output}"]).join()).concat(own.map(|{ flags, .. }| flags).join()).concat(told.map(|{ searches, .. }| searches).join()).concat(natives).concat(link_args).concat(lints).concat(["-o", Build.output_path(crate.output), unit.target.src_path.drop_prefix(Build.input_path(""))]),
		env: tool_env.append({ name: "CARGO_CRATE_NAME", value: crate.name }).concat(package_env(crate)).concat(if (crate.kind == Bin) [{ name: "CARGO_BIN_NAME", value: unit.target.name }] else []).concat(out_dir).concat(own.map(|asked| asked.env).join()),
		inputs: crate.sources.concat(kind_inputs).concat(linked.map(|library| Artifact({ producer: library.task, output: library.output, path: "deps/${library.output}", overlay: Bool.False }))).concat(script_outputs(runs.concat(inherited))),
		outputs: [Build.output(crate.output, crate.output)],
	})
}

## rustc loads macros as shared libraries. The toolchain has the libraries they
## need under run-time names only, and these linker scripts find them.
shared_musl = [
	Build.text("INPUT(/lib/ld-musl-x86_64.so.1)", "musl/libc.so"),
	Build.text("INPUT(/usr/lib/libgcc_s.so.1)", "musl/libgcc_s.so"),
]

switch : Bool -> Str
switch = |on| if (on) "on" else "off"

number : Str, Try(U32, [Null]) -> List(Str)
number = |option, value| match value {
	Ok(n) => ["${option}=${n.to_str()}"]
	Err(Null) => []
}
