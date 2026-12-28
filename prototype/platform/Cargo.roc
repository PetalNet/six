import Build
import Ci
import Oils
import Zig

## Cargo's command, environment, and output conventions live here, not in apps.
## Programs and libraries are for the build's target, which can be x64 or ARM64
## Linux. What runs during the build is for the machine that builds: macros, build
## scripts, `run`, `test` and `clippy`.
Cargo := [].{

	## The C library of what a plan builds for Linux, and of its tests. Rust, and
	## the macros and build scripts that run during a build, use glibc either way.
	##
	## With `Glibc`, a program loads the C library of the machine it runs on,
	## which for Rust's own library must be glibc 2.34 or newer. With `Musl`, the
	## program holds musl and runs on any Linux, and a library can go into a
	## program that Zig links. Programs for ARM64 Linux always hold musl.
	Libc : [Glibc, Musl]

	run : { root : Str, sources : List(Str), inputs : List(Build.Input), args : List(Str), outputs : List(Build.Output) } -> Build.Action
	run = |spec| command(
		spec.root,
		spec.sources,
		spec.inputs,
		["run", "--offline", "--locked", "--release", "--"].concat(spec.args),
		spec.outputs,
		[],
	)

	## What `binary` builds.
	Program := { root : Str, sources : List(Str), inputs : List(Build.Input), env : List(Build.Env), features : List(Str), binary : Str, libc : Libc ?? Glibc }

	## Lets Cargo build a whole program in one action. As the target decides
	## which, name the build with `Build.target`.
	binary : Program -> Build(Build.Action)
	binary = |spec| {
		features = if (spec.features.is_empty()) [] else ["--features", Str.join_with(spec.features, ",")]
		chosen(native(spec.libc)).and_then(
			|target| Build.all(supplies(target)).and_then(
				|_| {
					action = command(
						spec.root,
						spec.sources,
						spec.inputs.concat(std_input(target)).concat(if (target == Host) [] else [host_linker]),
						["build", "--offline", "--locked", "--release"].concat(features).concat(target_flags(target)),
						[Build.output(spec.binary, "target/${if (target == Host) "" else "${triple_of(target)}/"}release/${spec.binary}")],
						cross_env(target).concat(spec.env),
					)

					# Only `host_linker` needs the shell.
					if (target == Host) Build.ready(action) else Oils.with_shell(action)
				},
			),
		).with_origins([rust_dist, Oils.origin])
	}

	## What to build from a Cargo workspace. Six finds the crates that
	## Cargo.toml names by path, and those that they name in turn. `sources`
	## adds the package's own files, members that Cargo.toml finds by pattern,
	## and the only parts to use of a crate that holds more than its build
	## needs. The workspace's own crates also see the files it lists that no
	## crate holds. `name` prefixes the planning task. `settings` are values for
	## Cargo's `--config` that change what it plans, such as
	## `profile.dev.debug="line-tables-only"`.
	Workspace := { name : Str, root : Str, sources : List(Str), member : Str, binary : Str, features : List(Str), libc : Libc ?? Glibc, settings : List(Str) ?? [] }

	## A step that Cargo plans: compiling a crate, or running a build script.
	Unit : {
		member : Str,
		version : Str,
		kind : [Lib, StaticLib, SharedLib, Bin, ProcMacro, BuildScript, BuildScriptRun, Test, Doctest],
		features : List(Str),

		## What `compile` gives as an output, or a file inside one.
		output : Str,
		build : Build(Build.Built),
		link : (List(Linked) -> Build(Build.Built)),
	}

	## A static library that some task built, in any language, such as `libadd.a`.
	Linked : { built : Build.Built, output : Str }

	## Cargo's plan for one binary or static library, `root`, and everything it links.
	UnitGraph : { units : List(Unit), root : Unit }

	## One member of a Cargo workspace, or a package on its own, with `sources`
	## as in `Workspace`. Those outside `root` start with `../`.
	Member := { name : Str, root : Str, sources : List(Str), member : Str, features : List(Str), libc : Libc ?? Glibc, settings : List(Str) ?? [] }

	## A CI job, named after the member, that checks its format, runs Clippy,
	## builds it and tests it.
	ci_defaults : Member -> Ci.Job
	ci_defaults = |member| Ci.job(member.member, [format(member), clippy(member), build(member), test(member)])

	## Does what `cargo build` does for the member, without optimizing it.
	build : Member -> Build(Build.Built)
	build = |member| located(whole(member), |placed| plan_target(placed, "${member.name}:build", ["build"], []))
		.and_then(|graph| Build.all(graph.roots.map(|root| root.unit.build)))
		.and_then(|built| Build.group("${member.name}:build", "cargo", built))

	## Does what `cargo test` does for the member: builds its libraries and
	## examples, then runs its unit, integration and documentation tests.
	## Each crate and each test program is a cached action. A test sees the
	## member's `sources` and no network but its own loopback.
	test : Member -> Build(Build.Built)
	test = |member| checked_with(member, [])

	## Runs the member's unit and integration tests, and writes which lines of the
	## workspace's own crates they ran to the output `MEMBER.info`, in lcov's
	## format. `six build coverage` builds it. Like `cargo llvm-cov`, it sets
	## `cfg(coverage)`, and leaves out test files: those in a directory `tests`,
	## `examples` or `benches`, and those named `tests.rs`, `*_tests.rs` or
	## `*-tests.rs`. Paths start at the top of the repository.
	coverage : Member -> Build(Build.Built)
	coverage = |member| covered_with(member, [])

	## Like `coverage`, with `threads` as in `test_with`.
	coverage_with : Member, { threads : U64 } -> Build(Build.Built)
	coverage_with = |member, { threads }| covered_with(member, at_once(threads))

	## Like `test`, but each test program runs `threads` tests at once instead of
	## one per CPU. More helps tests that mostly wait.
	test_with : Member, { threads : U64 } -> Build(Build.Built)
	test_with = |member, { threads }| checked_with(member, at_once(threads))

	## Does what `cargo clippy --all-targets -- -D warnings` does for the member,
	## on the libraries that `test` builds. Any warning fails, so a package that
	## does not want a lint sets it to `allow`.
	clippy : Member -> Build(Build.Built)
	clippy = |member| located(
		whole(member),
		|placed| plan_units(placed, "${member.name}:clippy", all_targets.concat(target_flags(placed.target)), []).and_then(
			|graph| lint_levels(placed).and_then(
				|levels| Build.all(graph.members.map(|{ directory, lint, .. }| lint(levels.get(directory) ?? []))),
			),
		),
	)
		.and_then(|checks| Build.group("${member.name}:clippy", "cargo", checks))

	## Runs `cargo fmt --check` for the member.
	format : Member -> Build(Build.Built)
	format = |member| located(
		whole(member),
		|placed| Oils.task(
			"${member.name}:format",
			"cargo",
			Run({
				toolchain,
				argv: logged(inside(placed.directory, [cargo, "fmt", "--check", "--package", member.member, "--", "--color", "always"])),
				env: cargo_env,
				inputs: manifests(placed),
				outputs: [Build.output("log", "log")],
			}),
		),
	)

	## Asks Cargo how it would build the workspace's binary, after downloading
	## the crates.io packages that Cargo.lock pins.
	unit_graph : Workspace -> Build(UnitGraph)
	unit_graph = |workspace| located(workspace, |placed| plan_target(placed, workspace.name, ["build", "--release"], ["--bin", workspace.binary])).and_then(only_root)

	## Like `unit_graph`, but for the member's library, which must have the crate
	## type `staticlib`. Programs in other languages can link the result.
	library_graph : Member -> Build(UnitGraph)
	library_graph = |member| located(whole(member), |placed| plan_target(placed, member.name, ["build", "--release"], ["--lib"])).and_then(only_root)

	## Like `library_graph`, but for the member's shared library on Android,
	## which must have the crate type `cdylib`. `api` is the oldest Android API
	## level that it runs on. `ndk` is a release of Google's NDK, such as `r28c`,
	## with the SHA-256 of its archive for Linux.
	android : { name : Str, root : Str, sources : List(Str), member : Str, features : List(Str), cpu : [Arm64, X64], api : U16, ndk : { release : Str, sha256 : Str } } -> Build(UnitGraph)
	android = |{ name, root, sources, member, features, cpu, api, ndk }| {
		target = Android({ cpu, api, ndk })
		located(
			whole({ name, root, sources, member, features }),
			|placed| plan_units({ ..placed, target }, "${name}:${triple_of(target)}", ["build", "--release", "--target", triple_of(target)], ["--lib"]),
		).and_then(only_root)
	}

	## Performs a unit and what it needs, each as a cached action.
	compile : Unit -> Build(Build.Built)
	compile = |unit| unit.build

	## Like `compile`, but also links `libraries` into the unit itself.
	link : Unit, List(Linked) -> Build(Build.Built)
	link = |unit, libraries| (unit.link)(libraries)
}

## A path in the workspace, whose `root` is empty at the top of a repository.
under : Str, Str -> Str
under = |root, path| if (root.is_empty()) path else "${root}/${path}"

## A workspace whose `directory`, under `root`, holds Cargo.toml and
## Cargo.lock. It is empty unless some sources lie outside of it.
Placed : { name : Str, root : Str, directory : Str, sources : List(Str), member : Str, features : List(Str), settings : List(Str), target : Target, covers : Bool }

## What the crates run on, unlike the scripts and macros that build them.
Target : [Host, X64Musl, Arm64Linux, Android({ cpu : [Arm64, X64], api : U16, ndk : { release : Str, sha256 : Str } })]

whole : Cargo.Member -> Cargo.Workspace
whole = |{ name, root, sources, member, features, libc, settings }| { name, root, sources, member, features, binary: "", libc, settings }

## What a plan's crates run on, on the machine that builds.
native : Cargo.Libc -> Target
native = |libc| match libc {
	Glibc => Host
	Musl => X64Musl
}

## Adds the crates in this repository that the manifests lead to, then places
## the workspace. A crate that `sources` names any part of stays as it is there.
located : Cargo.Workspace, (Placed -> Build(a)) -> Build(a)
located = |workspace, next| {
	top = normal(workspace.root)
	listed = workspace.sources.map(|path| normal(under(top, path)))
	crates_beneath([top], []).and_then(
		|directories| {
			missing = directories.drop_if(|path| within(path, top) or listed.any(|other| within(path, other) or within(other, path)))
			outermost = missing.drop_if(|path| missing.any(|other| other != path and within(other, path)))
			next(place({ ..workspace, root: top, sources: workspace.sources.concat(outermost.map(|path| relative(top, path))) }))
		},
	).with_origins([crates_io, rust_dist, android_dist, Oils.origin])
}

## The directories of the crates in `next`, and of all that their manifests name.
crates_beneath : List(Str), List(Str) -> Build(List(Str))
crates_beneath = |next, known| match next.find_first(|path| path == ".." or path.starts_with("../")) {
	Ok(path) => Build.fail("Cargo needs the crate at ${path}, which is outside the repository")
	Err(_) if next.is_empty() => Build.ready(known)
	Err(_) => Build.all(next.map(|directory| Build.read_source(under(directory, "Cargo.toml"), |text| Ok(local_crates(text).map(|path| normal(under(directory, path))))))).and_then(
		|lists| {
			seen = known.concat(next)
			more = lists.join().fold([], |new, path| if (seen.contains(path) or new.contains(path)) new else new.append(path))
			crates_beneath(more, seen)
		},
	)
}

## The directories that a Cargo.toml names, relative to its own: dependencies
## and patches with a `path`, and workspace members, except by pattern.
local_crates : Str -> List(Str)
local_crates = |manifest| {
	lines = manifest.replace_each("'", "\"").split_on("\n").map(|line| (line.split_first("#").map_ok(|{ before, .. }| before) ?? line).trim())
	{ paths, workspace, .. } = lines.fold(
		{ section: "", paths: [], workspace: "" },
		|state, line| if line.starts_with("[") and line.ends_with("]") {
			{ ..state, section: line }
		} else if state.section == "[workspace]" {
			{ ..state, workspace: "${state.workspace}\n${line}" }
		} else if state.section.contains("dependencies") or state.section.starts_with("[patch") {
			{ ..state, paths: state.paths.concat(path_values(line)) }
		} else {
			state
		},
	)
	listed = match workspace.split_first("\nmembers") {
		Ok({ after, .. }) => quoted_in(after.split_first("]").map_ok(|{ before, .. }| before) ?? "")
		Err(_) => []
	}
	paths.concat(listed.drop_if(|path| ["*", "?", "["].any(|sign| path.contains(sign))))
}

## The value of each key `path` in a line, such as `a = { path = "../a" }`.
path_values : Str -> List(Str)
path_values = |line| {
	parts = line.split_on("\"")
	parts.map_with_index(
		|part, i| {
			key = part.trim().drop_suffix("=").trim()
			word = ["{", ",", "."].fold(key, |text, sign| text.replace_each(sign, " ")).split_on(" ").last() ?? ""
			if (i % 2 == 0 and part.trim().ends_with("=") and word == "path") [parts.get(i + 1) ?? ""] else []
		},
	).join()
}

## The strings in part of a manifest.
quoted_in : Str -> List(Str)
quoted_in = |text| text.split_on("\"").map_with_index(|part, i| if (i % 2 == 1) [part] else []).join()

## A path without `.` and, except at its start, without `..`.
normal : Str -> Str
normal = |path| Str.join_with(
	path.split_on("/").fold(
		[],
		|parts, part| if part == "" or part == "." {
			parts
		} else if part == ".." and !parts.is_empty() and parts.last() != Ok("..") {
			parts.drop_last(1)
		} else {
			parts.append(part)
		},
	),
	"/",
)

## The way from one directory of the repository to another.
relative : Str, Str -> Str
relative = |from, to| if within(from, to) {
	if (from.is_empty()) to else to.drop_prefix("${from}/")
} else {
	"../${relative(Str.join_with(from.split_on("/").drop_last(1), "/"), to)}"
}

## Moves `root` up until every source is under it.
place : Cargo.Workspace -> Placed
place = |{ name, root, sources, member, features, libc, settings, .. }| {
	rises = |path| path.split_on("/").keep_if(|part| part == "..").len()
	up = sources.fold(0, |most, path| if (rises(path) > most) rises(path) else most)
	parts = root.split_on("/")
	below = parts.take_last(up)
	{
		name,
		root: Str.join_with(parts.drop_last(up), "/"),
		directory: Str.join_with(below, "/"),
		sources: sources.map(|path| Str.join_with(below.drop_last(rises(path)).concat(path.split_on("/").drop_first(rises(path))), "/")),
		member,
		features,
		settings,
		target: native(libc),
		covers: Bool.False,
	}
}

## Every unit that Cargo planned, those it was asked for, and those of
## workspace members.
Planning : { units : List(Cargo.Unit), roots : List(Checked), members : List(Checked) }

## Runs the member's tests with `env`.
checked_with : Cargo.Member, List(Build.Env) -> Build(Build.Built)
checked_with = |member, env| located(whole(member), |placed| plan_units(placed, "${member.name}:test", ["test"].concat(target_flags(placed.target)), []))
	.and_then(|graph| Build.all(graph.roots.map(|root| (root.check)(env))))
	.and_then(|checks| Build.group("${member.name}:test", "cargo", checks))

at_once : U64 -> List(Build.Env)
at_once = |threads| [{ name: "RUST_TEST_THREADS", value: threads.to_str() }]

## Runs the member's tests with `env`, and reports the lines that they ran.
covered_with : Cargo.Member, List(Build.Env) -> Build(Build.Built)
covered_with = |member, env| Build.target(
	{ name: "${member.name}:coverage", group: "coverage", outputs: [report_name(member.member)] },
	located(
		whole(member),
		|placed| plan_units({ ..placed, covers: Bool.True }, "${member.name}:coverage", ["test", "--tests"].concat(target_flags(placed.target)), [])
			.and_then(|graph| Build.all(graph.roots.map(|root| (root.check)(env).and_then(|ran| root.unit.build.map(|program| { ran, program, output: root.unit.output })))))
			.and_then(|tests| llvm_tools.and_then(|tools| Oils.task("${member.name}:lcov", "cargo", lcov(placed, tools, tests)))),
	),
)

## `check` runs a unit's tests with more variables, or only builds it when it has
## none. `lint` takes the lint levels of the package in `directory`.
Checked : { directory : Str, unit : Cargo.Unit, check : (List(Build.Env) -> Build(Build.Built)), lint : (List(Str) -> Build(Build.Built)) }

only_root : Planning -> Build(Cargo.UnitGraph)
only_root = |{ units, roots, .. }| match roots {
	[root] => Build.ready({ units, root: root.unit })
	_ => Build.fail("Cargo planned ${roots.len().to_str()} root units instead of one")
}

report_name : Str -> Str
report_name = |member| "${member}.info"

## What reads the profiles that instrumented programs write. It must be of the
## same release as `toolchain.lock`.
llvm_tools : Build(Build.Built)
llvm_tools = Build.fetch({
	name: "//rust:llvm-tools",
	group: "cargo",
	url: "${rust_dist}/dist/llvm-tools-1.100.1-${triple}.tar.gz",
	digest: Sha256("71920493e4c45bf936db5885b47974317f9cff4cb0fa947c8daf5073a40336b3"),
	unpack: TarGz({ strip: 1 }),
})

## Turns what test programs recorded into one report.
lcov : Placed, Build.Built, List({ ran : Build.Built, program : Build.Built, output : Str }) -> Build.Action
lcov = |workspace, tools, tests| {
	bin = Build.input_path("llvm/llvm-tools-preview/lib/rustlib/${triple}/bin")
	top = Build.input_path(workspace.directory).drop_suffix("/").replace_each(".", "\\.")
	# Rust's own macros, what build scripts wrote, and downloaded crates.
	foreign = "^(/rustc|${Build.input_path("build")}/[^/]+/out|${Build.input_path("\\.six")})/"
	test_files = "^${top}/(.*/)?((tests|examples|benches)/|([0-9A-Za-z_-]+[_-])?tests\\.rs\$)"
	Run({
		toolchain,
		argv: [
			shell,
			"-ec",
			Str.join_with(
				[
					"${bin}/llvm-profdata merge -sparse -o /tmp/profile profiles/*/*",
					"${bin}/llvm-cov export --format=lcov --instr-profile=/tmp/profile --ignore-filename-regex=\"\$0\" \"\$@\" >/tmp/lcov",
					"sed 's|^SF:${Build.input_path("")}|SF:${under(workspace.root, "")}|' /tmp/lcov >${Build.output_path(report_name(workspace.member))}",
				],
				"\n",
			),
			"${foreign}|${test_files}",
		].concat(tests.map_with_index(|_, i| ["--object", "programs/${i.to_str()}"]).join()),
		env: script_env,
		inputs: [Build.artifact(tools, "source", "llvm")].concat(
			tests.map_with_index(|{ ran, program, output }, i| [Build.artifact(ran, "profile", "profiles/${i.to_str()}"), Build.artifact(program, output, "programs/${i.to_str()}")]).join(),
		),
		outputs: [Build.output(report_name(workspace.member), report_name(workspace.member))],
	})
}

lockfile : Placed -> Str
lockfile = |workspace| under(workspace.root, under(workspace.directory, "Cargo.lock"))

plan_units : Placed, Str, List(Str), List(Str) -> Build(Planning)
plan_units = |workspace, name, verb, selection| Build.read_source(lockfile(workspace), locked).and_then(
	|pins| Build.all(pins.map(download).concat(supplies(workspace.target))).and_then(
		|_| Build.all([
			quietly("${name}:plan", plan_action(workspace, verb, selection, pins)),
			quietly("${workspace.name}:metadata", metadata_action(workspace, pins)),
			conditions(Host),
			conditions(workspace.target),
		]),
	),
).and_then(
	|built| match built {
		[plan, metadata, own, other] => Build.all([contents(plan, "units.json"), contents(metadata, "metadata.json"), contents(own, "cfg"), contents(other, "cfg")])
		_ => Build.fail("Cargo's plan is incomplete")
	},
).and_then(
	|texts| match texts {
		[units, metadata, own, other] => match parse_units(workspace, !selection.is_empty(), units, metadata, { host: script_cfg(own), target: script_cfg(other) }) {
			Ok(graph) => Build.ready(graph)
			Err(message) => Build.fail(message)
		}
		_ => Build.fail("Cargo's plan is incomplete")
	},
)

## What the build's target is to Cargo, which is `native` on x64 Linux.
chosen : Target -> Build(Target)
chosen = |native_target| Build.targeted.and_then(
	|target| match target {
		X64Linux => Build.ready(native_target)
		Arm64Linux => Build.ready(Arm64Linux)
		_ => Build.fail("Six cannot build Rust for Windows; pass --target x64-linux or arm64-linux")
	},
)

plan_target : Placed, Str, List(Str), List(Str) -> Build(Planning)
plan_target = |workspace, name, verb, selection| chosen(workspace.target).and_then(|target| plan_units({ ..workspace, target }, name, verb.concat(target_flags(target)), selection))

target_flags : Target -> List(Str)
target_flags = |target| if (target == Host) [] else ["--target", triple_of(target)]

## The conditions that rustc sets for a target.
conditions : Target -> Build(Build.Built)
conditions = |target| {
	name = if (target == Host) "//cargo:cfg" else "//cargo:cfg:${triple_of(target)}"
	Build.task(name, "cargo", Capture({ toolchain, argv: [rustc_path, "--print", "cfg"].concat(target_flags(target)), env: tool_env, inputs: [], output: "cfg" })).quiet()
}

contents : Build.Built, Str -> Build(Str)
contents = |built, name| Build.read(built, name, |text| Ok(text))

toolchain = "toolchain.lock"

cargo = "/usr/local/bin/cargo"

rustc_path = "/usr/local/bin/rustc"

triple = "x86_64-unknown-linux-gnu"

triple_of : Target -> Str
triple_of = |target| match target {
	Host => triple
	X64Musl => "x86_64-unknown-linux-musl"
	Arm64Linux => "aarch64-unknown-linux-musl"
	Android({ cpu, .. }) => "${cpu_name(cpu)}-linux-android"
}

cpu_name : [Arm64, X64] -> Str
cpu_name = |cpu| match cpu {
	Arm64 => "aarch64"
	X64 => "x86_64"
}

rust_dist = "https://static.rust-lang.org"

android_dist = "https://dl.google.com"

## Rust's standard library for a target, and the target's C library. The
## standard library must be of the same release as `toolchain.lock`.
supplies : Target -> List(Build(Build.Built))
supplies = |target| match target {
	Host => []
	X64Musl => [standard(target, "5cd530036c54266a16d25ced0bc4ee3e7ceb8fafddff22086b353f9542339673")]
	Arm64Linux => [standard(target, "0ad9f0797298bf3d6fbaab5b09fcfd84416dc183465291b87ebfc9a9a69cfb09")]
	Android({ cpu, ndk, .. }) => [
		standard(
			target,
			match cpu {
				Arm64 => "15af0b8abb41fdf5cc2a8f6f89fb3360549d8ba67de65a1b696127f9747069ca"
				X64 => "43f7af28b074aecbd51a43447defd28dc22848937eec22327400c8aeb27807f1"
			},
		),
		Build.fetch({
			name: "//android:ndk-${ndk.release}.zip",
			group: "cargo",
			url: "${android_dist}/android/repository/android-ndk-${ndk.release}-linux.zip",
			digest: Sha256(ndk.sha256),
			unpack: File,
		}).and_then(|archive| Oils.task(ndk_name(ndk.release), "cargo", unpack_ndk(archive))),
	]
}

standard : Target, Str -> Build(Build.Built)
standard = |target, sha256| Build.fetch({
	name: std_name(target),
	group: "cargo",
	url: "${rust_dist}/dist/rust-std-1.100.1-${triple_of(target)}.tar.gz",
	digest: Sha256(sha256),
	unpack: TarGz({ strip: 1 }),
})

std_name : Target -> Str
std_name = |target| "//rust:std:${triple_of(target)}"

ndk_name : Str -> Str
ndk_name = |release| "//android:ndk-${release}"

ndk_path = ".six/ndk"

std_path = ".six/std"

## Where rustc finds the target's standard library.
std_libraries : Target -> Str
std_libraries = |target| Build.input_path("${std_path}/rust-std-${triple_of(target)}/lib/rustlib/${triple_of(target)}/lib")

## Tells rustc where that is, and the C library that came with it.
std_flags : Target -> List(Str)
std_flags = |target| match target {
	Host => []
	Android(_) => ["-L${std_libraries(target)}"]
	_ => ["-L${std_libraries(target)}", "-Lnative=${std_libraries(target)}/self-contained"]
}

## The NDK holds a whole compiler. This keeps its C library and what programs
## link from its compiler's own directory.
unpack_ndk : Build.Built -> Build.Action
unpack_ndk = |archive| Run({
	toolchain,
	argv: [
		shell,
		"-ec",
		Str.join_with(
			[
				"unzip -q ndk.zip '*/toolchains/llvm/prebuilt/linux-x86_64/sysroot/*' '*/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/*/lib/linux/*' -d /tmp/ndk",
				"mkdir -p ${ndk_path}",
				"cp -R /tmp/ndk/*/toolchains/llvm/prebuilt/linux-x86_64/sysroot ${ndk_path}/sysroot",
				"cp -R /tmp/ndk/*/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/*/lib/linux ${ndk_path}/clang",
			],
			"\n",
		),
	],
	env: [{ name: "PATH", value: "/usr/bin:/bin" }],
	inputs: [Build.artifact(archive, "source", "ndk.zip")],
	outputs: [Build.tree("ndk", ndk_path)],
})

std_input : Target -> List(Build.Input)
std_input = |target| if (target == Host) [] else [Artifact({ producer: std_name(target), output: "source", path: std_path, overlay: Bool.False })]

ndk_input : Target -> List(Build.Input)
ndk_input = |target| match target {
	Android({ ndk, .. }) => [Artifact({ producer: ndk_name(ndk.release), output: "ndk", path: ndk_path, overlay: Bool.False })]
	_ => []
}

## What the NDK's own compiler adds when it links a shared library. Devices
## with pages of 16 KiB need the alignment.
android_link : Target -> List(Str)
android_link = |target| match target {
	Android({ cpu, api, .. }) => {
		libraries = Build.input_path("${ndk_path}/sysroot/usr/lib/${triple_of(target)}")
		own = Build.input_path("${ndk_path}/clang")
		["-Clinker-flavor=ld.lld"].concat(
			[
				"-L${libraries}/${api.to_str()}",
				"-L${libraries}",
				"-L${own}/${cpu_name(cpu)}",
				"${libraries}/${api.to_str()}/crtbegin_so.o",
				"${libraries}/${api.to_str()}/crtend_so.o",
				"${own}/libclang_rt.builtins-${cpu_name(cpu)}-android.a",
				"-zmax-page-size=16384",
			].map(|arg| "-Clink-arg=${arg}"),
		)
	}
	_ => []
}

tool_env = [{ name: "HOME", value: "/tmp" }, { name: "PATH", value: "/usr/local/bin" }].concat(colors)

## Rust's test runner and rustfmt look up the terminal's colors in a database that
## the sandbox lacks. With this MSYSCON they use the usual ones instead.
colors = [{ name: "TERM", value: "xterm-256color" }, { name: "MSYSCON", value: "mintty.exe" }]

script_env = [{ name: "HOME", value: "/tmp" }, { name: "PATH", value: "${Build.input_path("build/tools")}:/usr/local/bin:/usr/bin:/bin" }, { name: "ZIG_LIB_DIR", value: "/lib" }]

## Links for every target. Another target's standard library brings all that
## its programs hold.
lld = "/usr/local/lib/rustlib/${triple}/bin/rust-lld"

linker = "linker=${lld}"

## For glibc, rustc expects a C compiler to add the code that starts a program,
## and to know where the C library and the library that unwinds a panic are. Six
## has none, so the linker gets these for what runs during the build.
host_search = ["-L${compiler("glibc")}", "-L/usr/lib", "--dynamic-linker=/lib64/ld-linux-x86-64.so.2"]

host_start = "/usr/lib/Scrt1.o"

## rustc's options for linking a program, or else a library that it loads.
host_link : Bool -> List(Str)
host_link = |program| host_search.concat(if (program) [host_start] else []).map(|arg| "link-arg=${arg}")

## The toolchain has the library that unwinds a panic under its run-time name
## only, and this linker script finds it.
host_libraries : Build.Input
host_libraries = Build.text("INPUT(/usr/lib/libgcc_s.so.1)", "build/tools/glibc/libgcc_s.so")

## To what runs during a build for another target, Cargo passes a linker and no
## options, so this script is that linker. rustc tells how to call one from its name.
host_lld = compiler("rust-lld")

host_linker : Build.Input
host_linker = Build.text(
	Str.join_with(
		[
			"#!${shell}",
			"start=${host_start}",
			"for arg do case \$arg in -shared) start= ;; esac; done",
			"exec ${lld} \"\$@\" ${Str.join_with(host_search, " ")} \$start",
			"",
		],
		"\n",
	),
	"build/tools/rust-lld",
)

## Whether rustc links the crate for the machine that builds.
links_here : Crate -> Bool
links_here = |crate| crate.target == Host and crate.kind != Lib and crate.kind != StaticLib

cargo_env = [
	{ name: "HOME", value: "/tmp" },
	{ name: "PATH", value: "/usr/local/bin" },
	{ name: "CARGO_HOME", value: "/tmp/cargo" },
	{ name: "CARGO_TARGET_DIR", value: "/tmp/out/target" },
	{ name: "RUSTFLAGS", value: Str.join_with([linker].concat(host_link(Bool.True)).map(|option| "-C ${option}"), " ") },
	{ name: "CARGO_TERM_COLOR", value: "always" },
].concat(colors)

## With `--target`, Cargo gives RUSTFLAGS only to what is for the target.
cross_env : Target -> List(Build.Env)
cross_env = |target| if (target == Host) [] else [
	{ name: "RUSTFLAGS", value: Str.join_with(["-C ${linker}"].concat(std_flags(target)), " ") },
	{ name: "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER", value: host_lld },
]

manifests : Placed -> List(Build.Input)
manifests = |{ root, directory, sources, .. }| ["Cargo.toml", "Cargo.lock"].map(|file| under(directory, file)).concat(sources).map(|path| Build.source(under(root, path), path))

## Cargo plans from the manifests and from which files there are, so an edit to
## code leaves a plan, and all that follows from it, as it was.
outlines : Placed -> List(Build.Input)
outlines = |{ root, directory, sources, .. }| ["Cargo.toml", "Cargo.lock"].map(|file| under(directory, file)).map(|path| Build.source(under(root, path), path)).concat(sources.map(|path| Build.outline(under(root, path), path, ["Cargo.toml", "Cargo.lock", ".cargo"])))

command = |root, sources, inputs, args, outputs, extra_env| Run({
	toolchain,
	argv: [cargo].concat(args),
	env: cargo_env.drop_if(|{ name, .. }| extra_env.any(|other| other.name == name)).concat(extra_env),
	inputs: ["Cargo.toml", "Cargo.lock"].concat(sources).map(|path| Build.source(under(root, path), path)).concat(inputs).append(host_libraries),
	outputs,
})

## A crates.io package that Cargo.lock pins.
Pin : { member : Str, version : Str, checksum : Str }

crates_io = "https://static.crates.io"

registry = "registry+https://github.com/rust-lang/crates.io-index"

## Cargo reads the downloaded crates as if `cargo vendor` had written them.
replace_registry = ["--config", "source.crates-io.replace-with=\"six\"", "--config", "source.six.directory=\"${Build.input_path(".six/vendor")}\""]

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

## The downloaded crates, and the list that `vendoring` lays them out from.
vendored : List(Pin) -> List(Build.Input)
vendored = |pins| pins.map(
	|{ member, version, .. }| Artifact({ producer: download_name(member, version), output: "source", path: ".six/crates/${member}-${version}", overlay: Bool.False }),
).append(Build.text(Str.join_with(pins.map(|{ member, version, checksum }| "${member}-${version} ${checksum}\n"), ""), ".six/crates.txt"))

## Runs Cargo beside a directory like the one that `cargo vendor` writes. Cargo
## wants a checksum among each crate's files. A mounted crate cannot hold one
## without mounting its entries one by one, and bubblewrap makes too few mounts
## for hundreds of crates, so this links the entries instead.
vendoring : Str, List(Str) -> List(Str)
vendoring = |directory, argv| [
	shell,
	"-ec",
	Str.join_with(
		[
			"while read -r crate checksum; do",
			"  /bin/mkdir -p \".six/vendor/\$crate\"",
			"  /bin/ln -s \"\$PWD/.six/crates/\$crate\"/* \".six/vendor/\$crate/\"",
			"  printf '{\"files\":{},\"package\":\"%s\"}' \"\$checksum\" >\".six/vendor/\$crate/.cargo-checksum.json\"",
			"done <.six/crates.txt",
			"exec \"\$@\"",
		],
		"\n",
	),
	"six",
].concat(inside(directory, argv))

## Starts a command in a directory of the inputs.
inside : Str, List(Str) -> List(Str)
inside = |directory, argv| if (directory.is_empty()) argv else [shell, "-c", "cd \"\$0\" && exec \"\$@\"", directory].concat(argv)

plan_action : Placed, List(Str), List(Str), List(Pin) -> Build.Action
plan_action = |workspace, verb, selection, pins| Capture({
	toolchain,
	argv: vendoring(workspace.directory, cargo_command(workspace, verb.concat(["--unit-graph", "-Zunstable-options"]), selection, pins)),
	# The toolchain is pinned, so its unstable plan format is too.
	env: cargo_env.append({ name: "RUSTC_BOOTSTRAP", value: "1" }),
	inputs: outlines(workspace).concat(vendored(pins)),
	output: "units.json",
})

cargo_command : Placed, List(Str), List(Str), List(Pin) -> List(Str)
cargo_command = |workspace, verb, selection, pins| {
	features = if (workspace.features.is_empty()) [] else ["--features", Str.join_with(workspace.features, ",")]
	settings = workspace.settings.map(|setting| ["--config", setting]).join()
	[cargo].concat(verb).concat(["--offline", "--locked", "-Zfeature-unification", "--package", workspace.member]).concat(selection).concat(features).concat(settings).concat(if (pins.is_empty()) [] else replace_registry)
}

all_targets = ["build", "--all-targets"]

## Cargo's unit graph leaves out the lint levels in manifests, so this runs the
## whole build with a stand-in for rustc that records them for each package in
## the checkout and compiles nothing.
lint_levels : Placed -> Build(Dict(Str, List(Str)))
lint_levels = |workspace| Build.read_source(lockfile(workspace), locked).and_then(
	|pins| quietly(
		"${workspace.name}:lints",
		Run({
			toolchain,
			argv: vendoring(workspace.directory, cargo_command(workspace, all_targets, [], pins)),
			env: tool_env.concat([
				{ name: "CARGO_HOME", value: "/tmp/cargo" },
				{ name: "CARGO_TARGET_DIR", value: "/tmp/target" },
				{ name: "RUSTC_WRAPPER", value: Build.input_path(".six/rustc") },
				{ name: "RUSTC_BOOTSTRAP", value: "1" },
			]),
			inputs: outlines(workspace).concat(vendored(pins)).append(Build.text(recorder, ".six/rustc")),
			outputs: [Build.output("levels", "levels")],
		}),
	),
).and_then(
	|built| Build.read(
		built,
		"levels",
		|text| Ok(
			text.trim_end().split_on("\n").fold(
				Dict.empty(),
				|levels, line| match line.split_on("\t") {
					[manifest, .. as flags] => levels.insert(manifest.drop_prefix(Build.input_path("")).drop_prefix("/tmp/work"), flags)
					[] => levels
				},
			),
		),
	),
)

recorder : Str
recorder = Str.join_with(
	[
		"#!${shell}",
		"case \" \$* \" in *' --crate-name ___ '*|*' -vV '*) exec \"\$@\" ;; esac",
		"tab=\$(printf '\\t') line=\$CARGO_MANIFEST_DIR name= out= extra= types=",
		"while [ \$# -gt 0 ]; do",
		"  case \$1 in",
		"    --crate-name) name=\$2; shift ;;",
		"    --crate-type) types=\"\$types \$2\"; shift ;;",
		"    --out-dir) out=\$2; shift ;;",
		"    -C) case \$2 in extra-filename=*) extra=\${2#*=} ;; esac; shift ;;",
		"    --check-cfg) line=\$line\$tab\$1\$tab\$2; shift ;;",
		"    --allow=*|--warn=*|--deny=*|--forbid=*) line=\$line\$tab\$1 ;;",
		"  esac",
		"  shift",
		"done",
		"case \$CARGO_MANIFEST_DIR in ${Build.input_path(".six/")}*) ;; *) echo \"\$line\" >>${Build.output_path("levels")} ;; esac",
		"echo \"\$out/\$name\$extra.d:\" >\"\$out/\$name\$extra.d\"",
		"for type in \${types:-bin}; do",
		"  case \$type in",
		"    bin) printf '#!${shell}\\n' >\"\$out/\$name\$extra\"; /bin/chmod +x \"\$out/\$name\$extra\" ;;",
		"    proc-macro) : >\"\$out/lib\$name\$extra.so\" ;;",
		"    cdylib|dylib) : >\"\$out/lib\$name.so\" ;;",
		"    staticlib) : >\"\$out/lib\$name\$extra.a\" ;;",
		"    *) : >\"\$out/lib\$name\$extra.rlib\"; : >\"\$out/lib\$name\$extra.rmeta\" ;;",
		"  esac",
		"done",
		"",
	],
	"\n",
)

## What crates can ask Cargo about their package, such as its description.
metadata_action : Placed, List(Pin) -> Build.Action
metadata_action = |workspace, pins| Capture({
	toolchain,
	argv: vendoring(workspace.directory, [cargo, "metadata", "--format-version", "1", "--offline", "--locked"].concat(if (pins.is_empty()) [] else replace_registry)),
	env: cargo_env,
	inputs: outlines(workspace).concat(vendored(pins)),
	output: "metadata.json",
})

## The part of `cargo build --unit-graph` that decides how rustc runs.
Planned : {
	pkg_id : Str,

	## The target, or null for what runs during the build.
	runs_on : Nullable,
	mode : Str,
	target : { name : Str, kind : List(Str), src_path : Str, edition : Str },
	profile : {
		name : Str,
		opt_level : Str,
		lto : Str,
		codegen_units : Try(U32, [Null]),
		debuginfo : Str,
		incremental : Bool,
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

Kind : [Lib, StaticLib, SharedLib, Bin, ProcMacro, BuildScript, BuildScriptRun, Test, Doctest]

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
	target : Target,

	## rustc's options for link-time optimization.
	lto : List(Str),

	## Whether it counts which of its lines run.
	covered : Bool,
}

## `artifact` tells whether the plan is for one program or static library.
parse_units : Placed, Bool, Str, Str, Conditions -> Try(Planning, Str)
parse_units = |workspace, artifact, units_json, metadata_json, cfg| {
	plan : { units : List(Planned), roots : List(U64) }
	# Roc reserves the names of some fields.
	plan = Json.parse(plain_profiles(units_json).replace_each("\"platform\":", "\"runs_on\":")).map_err(|_| "cannot read Cargo's unit graph")?
	metadata : { crates : List(Package), workspace_members : List(Str) }
	metadata = Json.parse(metadata_json.replace_each("\"packages\":", "\"crates\":").replace_each("\"targets\":", "\"builds\":")).map_err(|_| "cannot read Cargo's metadata")?
	infos = Dict.from_list(metadata.crates.map(|info| (info.id, info)))
	checkouts = metadata.crates.keep_if(|info| info.source == Err(Null)).map(directory_of)
	# Files that no crate holds, such as documents that tests read.
	outside = workspace.sources.drop_if(|path| checkouts.any(|other| within(other, path) or within(path, other)))
	targeted = plan.roots.fold_try(Set.empty(), |seen, root| for_target(plan.units, seen, root))?
	on_host = for_host(plan.units)?
	crates = plan.units.map_with_index(|unit, i| (unit, i)).map_try(
		|(unit, i)| {
			info = infos.get(unit.pkg_id).map_err(|_| "Cargo's metadata lacks ${unit.pkg_id}")?
			describe(workspace, checkouts, metadata.workspace_members.contains(unit.pkg_id), outside, unit, info, targeted.contains(i), on_host.contains(i), artifact and plan.roots.contains(i))
		},
	)?
	context = { crates, cfg, members: metadata.workspace_members }
	builds = crates.map_with_index(|_, i| i).fold_try(Dict.empty(), |done, i| assemble(context, done, i))?
	checked = crates.map_with_index(|crate, i| (crate, i)).map_try(
		|(crate, i)| {
			{ build, link, check, lint } = at_build(builds, i)?
			Ok({
				directory: crate.directory,
				unit: { member: crate.member, version: crate.version, kind: crate.kind, features: crate.unit.features, output: crate.output, build, link },
				check,
				lint,
			})
		},
	)?
	Ok({
		units: checked.map(|{ unit, .. }| unit),
		roots: plan.roots.map_try(|i| at(checked, i))?,
		members: checked.map_with_index(|one, i| (one, i)).keep_if(
			|({ unit, .. }, i)| unit.kind != BuildScriptRun and plan.units.get(i).map_ok(|planned| metadata.workspace_members.contains(planned.pkg_id)) ?? Bool.False,
		).map(|(one, _)| one),
	})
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

## What macros and build scripts link, which may include crates of the binary.
for_host : List(Planned) -> Try(Set(U64), Str)
for_host = |units| units.keep_if(|unit| is_macro(unit) or (is_script(unit) and !is_run(unit))).fold_try(
	Set.empty(),
	|seen, unit| unit.dependencies.fold_try(seen, |state, { index, .. }| for_target(units, state, index)),
)

## As Cargo does: what links the target's crates optimizes them together, and
## they carry only the bitcode for that. Crates that a macro or a build script
## links too also need machine code. Those programs themselves never need it.
link_time : Str, Kind, Bool, Bool -> List(Str)
link_time = |setting, kind, targeted, on_host| {
	without = ["embed-bitcode=no"]
	match setting {
		"false" => without
		_ if !targeted or kind == ProcMacro or kind == BuildScript => without
		"off" => ["lto=off"].concat(without)
		_ if kind == Lib => if (on_host) [] else ["linker-plugin-lto"]
		"true" => ["lto"]
		_ => ["lto=${setting}"]
	}
}

directory_of : Package -> Str
directory_of = |info| info.manifest_path.drop_prefix(Build.input_path("")).drop_suffix("Cargo.toml").drop_suffix("/")

within : Str, Str -> Bool
within = |directory, path| directory.is_empty() or path == directory or path.starts_with("${directory}/")

## Finds a unit's sources, with `outside` among them for a workspace member, or
## explains why Six cannot build it.
describe : Placed, List(Str), Bool, List(Str), Planned, Package, Bool, Bool, Bool -> Try(Crate, Str)
describe = |workspace, checkouts, is_member, outside, unit, package_info, targeted, on_host, is_root| {
	name = unit.target.name.replace_each("-", "_")
	{ name: member, version, source, .. } = package_info
	reject = |reason| Err("${member} ${version}: ${reason}")
	from = match source {
		Err(_) => Checkout
		Ok(url) if url == registry => Registry
		Ok(_) => {
			return reject("only workspace and crates.io crates are supported")
		}
	}
	directory = directory_of(package_info)
	# A plan may build a crate for several targets.
	prefix = if (workspace.target == Host) "//cargo:" else "//cargo:${triple_of(workspace.target)}:"
	base = "${prefix}${if (targeted) "" else "host:"}${member}@${version}"
	target = if (unit.runs_on == Err(Null)) Host else workspace.target
	on_android = match target {
		Android(_) => Bool.True
		_ => Bool.False
	}
	(kind, output, task) = match (unit.mode, unit.target.kind) {
		("run-custom-build", _) => (BuildScriptRun, "out", "${base}/build-script-run")
		("build", ["custom-build"]) => (BuildScript, "build-script", "${base}/build-script")
		("build", ["proc-macro"]) => (ProcMacro, "library/lib${name}-${version}.so", base)
		("build", kinds) if on_android and is_root and kinds.contains("cdylib") => (SharedLib, "library/lib${name}.so", "${base}/lib${name}.so")
		("build", _) if on_android and is_root => {
			return reject("the library needs the crate type cdylib")
		}
		("build", kinds) if kinds.contains("staticlib") and (is_root or !(kinds.contains("lib") or kinds.contains("rlib"))) => (StaticLib, "lib${name}.a", "${base}/lib${name}.a")
		("build", _) if is_root and unit.target.kind != ["bin"] => {
			return reject("the library needs the crate type staticlib")
		}
		("build", ["lib"]) => (Lib, "library/lib${name}-${version}.rlib", base)
		("build", ["rlib"]) => (Lib, "library/lib${name}-${version}.rlib", base)
		("build", ["bin"]) => (Bin, unit.target.name, "${base}/${unit.target.name}")
		("build", ["example"]) => (Bin, unit.target.name, "${base}/example/${unit.target.name}")
		("test", [_]) if has_programs(unit, package_info) => {
			return reject("integration tests that run the package's own programs are not supported")
		}
		("test", [first, ..]) => (Test, "test", "${base}/test/${first}/${unit.target.name}")
		("doctest", _) => (Doctest, "log", "${base}/doctest")
		_ => {
			return reject("${Str.join_with(unit.target.kind, ", ")} targets are not supported")
		}
	}
	# Packages can hold others, whose files are not their own.
	inner = checkouts.keep_if(|other| other != directory and within(directory, other))
	listed = workspace.sources.keep_if(|path| path != directory and within(directory, path) and !inner.any(|other| within(other, path)))
	sources = match from {
		Registry => [Artifact({ producer: download_name(member, version), output: "source", path: directory, overlay: Bool.False })]
		Checkout => (if (listed.is_empty()) [directory] else listed).concat(if (is_member) outside else []).map(|path| Build.source(under(workspace.root, path), path))
	}
	lto = link_time(unit.profile.lto, kind, targeted, on_host)
	covered = workspace.covers and is_member and kind != ProcMacro and kind != BuildScript
	Ok({ member, version, directory, name, from, kind, output, task, sources, unit, package_info, target, lto, covered })
}

## Whether an integration test could ask for a program of its package.
has_programs : Planned, Package -> Bool
has_programs = |unit, package_info| unit.target.kind == ["test"] and package_info.builds.any(|{ kind }| kind == ["bin"])

Context : { crates : List(Crate), cfg : Conditions, members : List(Str) }

## The CARGO_CFG_ variables of build scripts.
Conditions : { host : List(Build.Env), target : List(Build.Env) }

Assembled : { build : Build(Build.Built), link : (List(Cargo.Linked) -> Build(Build.Built)), check : (List(Build.Env) -> Build(Build.Built)), lint : (List(Str) -> Build(Build.Built)) }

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
	dependency = crate.from == Registry
	cargo_task = |name, scripted, action| if scripted {
		if (dependency) quietly(name, action) else Oils.task(name, "cargo", action)
	} else {
		task = Build.task(name, "cargo", action)
		if (dependency) task.quiet() else task
	}
	work = if crate.kind == BuildScriptRun {
		program = at(needs.map_try(|need| at(context.crates, need))?.keep_if(|need| need.kind == BuildScript), 0)?
		|name, _, told, _, _| cargo_task(name, Bool.True, run_script(context.cfg, crate, program, runs, told))
	} else {
		|name, tool, told, libraries, env| {
			action = with_env(with_libraries(rustc(tool, crate, externs, linked, runs, inherited, told), libraries), env)

			# rustc runs by itself, and rustdoc in a script that keeps its log.
			scripted = match tool {
				Rustc => Bool.False
				_ => Bool.True
			}
			run = |whole_action| cargo_task(name, scripted, incremental(context.members, crate, tool, linked, whole_action))
			if (told.any(|asked| asked.libraries.contains(cxx_library))) standard_cxx(crate.target).and_then(|library| run(with_cxx(action, library))) else run(action)
		}
	}
	ready = Build.all(built.map(|need| need.build))
	step = |name, outputs, make| if scripts.is_empty() {
		ready.and_then(|_| make(name, []))
	} else {
		# What a script prints decides how rustc runs. The target shares that
		# decision between the crates that depend on this one.
		Build.target(
			{ name, group: "cargo", outputs },
			ready.and_then(|_| Build.all(scripts.map(|run| Build.read({ producer: run.task }, "directives", parse_directives)))).and_then(|told| make("${name}:chosen", told)),
		)
	}
	outputs = match crate.kind {
		BuildScriptRun => ["out", "directives"]
		Lib => ["library"]
		SharedLib => ["library"]
		ProcMacro => ["library"]
		_ => [crate.output]
	}
	tool = if (crate.kind == Doctest) Rustdoc else Rustc
	making = |libraries, env| step(crate.task, outputs, |name, told| work(name, tool, told, libraries, env))
	link = |libraries| making(libraries, [])
	build = link([])
	check = |env| match crate.kind {
		Test => build.and_then(|_| step("${crate.task}/run", if (crate.covered) ["log", "profile"] else ["log"], |name, told| Oils.task(name, "cargo", with_env(run_tests(crate, runs, told), env))))
		Doctest => making([], env)
		_ => build
	}
	lint = |levels| step("${crate.task}/clippy", ["log"], |name, told| Oils.task(name, "cargo", incremental(context.members, crate, Clippy(levels), linked, rustc(Clippy(levels), crate, externs, linked, runs, inherited, told))))
	Ok(done.insert(i, { build, link, check, lint }))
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

with_env : Build.Action, List(Build.Env) -> Build.Action
with_env = |action, env| match action {
	Run(spec) => Run({ ..spec, env: spec.env.concat(env) })
	RunIn(spec) => RunIn({ ..spec, env: spec.env.concat(env) })
	_ => action
}

## Lets rustc reuse its work on the workspace's members, where Cargo would. Other
## crates with a path, such as patched ones, rarely change, and state would only
## slow their first build and keep CI from sharing what uses them. Nor does it
## for coverage, as `cargo llvm-cov` does not either.
##
## One crate can link others with different features, and rustc reuses little
## between those, so each such build has a state of its own. Cargo lists crates in
## no fixed order, so a sum tells the features apart. If two agree, rustc copes.
incremental : List(Str), Crate, [Rustc, Clippy(List(Str)), Rustdoc], List(Crate), Build.Action -> Build.Action
incremental = |members, crate, tool, linked, action| match action {
	Run({ toolchain: lock, argv, env, inputs, outputs }) if members.contains(crate.package_info.id) and crate.unit.profile.incremental and tool != Rustdoc and !crate.covered => {
		verb = if (tool == Rustc) "build" else "clippy"
		features = linked.fold(0, |sum, one| one.unit.features.fold(sum, |total, feature| feature.to_utf8().fold(total, |bytes, byte| bytes + byte.to_u64())))
		RunAgain({
			state: Str.join_with([verb, crate.task, crate.directory, crate.unit.profile.name, features.to_str()].concat(crate.unit.features), "\n"),
			again: ["-Cincremental=${Build.state_path}"],
			toolchain: lock,
			argv,
			env,
			inputs,
			outputs,
		})
	}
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

## A script for another target may still compile programs that it runs itself.
compilers_for : Target -> List(Build.Env)
compilers_for = |target| match target {
	Host => compilers
	_ => {
		named = |tool, other| "${tool}_${triple_of(other).replace_each("-", "_")}"
		[
			{ name: named("CC", Host), value: compiler("cc") },
			{ name: named("CXX", Host), value: compiler("c++") },
			{ name: named("CC", target), value: compiler("target-cc") },
			{ name: named("CXX", target), value: compiler("target-c++") },
			{ name: "CC", value: compiler("target-cc") },
			{ name: "CXX", value: compiler("target-c++") },
			{ name: "AR", value: compiler("ar") },
		].concat(if (target == Arm64Linux or target == X64Musl) [{ name: "CXXSTDLIB", value: cxx_library }] else [])
	}
}

compiler : Str -> Str
compiler = |name| Build.input_path("build/tools/${name}")

## Zig names the target in its own way, and refuses the name that Rust uses. It
## would also add checks to unoptimized C that need a library, and debug
## information that nobody asked for, which makes SQLite nine times as large.
## Rust links programs that can load anywhere, so their C must allow it.
compiler_files : List(Build.Input)
compiler_files = ["cc", "c++"].map(|name| Build.text(compiler_script(name, zig_host, ""), "build/tools/${name}")).concat([Build.text("#!${shell}\nexec /zig ar \"\$@\"\n", "build/tools/ar"), host_libraries])

## Zig's name for the machine that builds, with the glibc that `toolchain.lock` pins.
zig_host = "x86_64-linux-gnu.2.44"

## Zig's name for a target, for the C that scripts compile.
zig_name : Target -> Str
zig_name = |target| match target {
	X64Musl => Zig.triple(X64Linux)
	Arm64Linux => Zig.triple(Arm64Linux)
	_ => zig_host
}

compiler_script : Str, Str, Str -> Str
compiler_script = |name, zig_target, setting| Str.join_with(
	[
		"#!${shell}",
		"debug=-g0",
		"for arg do",
		"  shift",
		"  case \$arg in --target=*) continue ;; -g*) debug= ;; esac",
		"  set -- \"\$@\" \"\$arg\"",
		"done",
		"${setting}exec /zig ${name} -target ${zig_target} -fPIC -fno-sanitize=undefined \$debug \"\$@\"",
		"",
	],
	"\n",
)

## Zig has no C library for Android, so this points it to the NDK's. Scripts
## also ask rustc what it can compile for the target, which needs the target's
## standard library.
compiler_files_for : Target -> List(Build.Input)
compiler_files_for = |target| {
	crossing = |zig_target, setting| compiler_files.concat(["cc", "c++"].map(|name| Build.text(compiler_script(name, zig_target, setting), "build/tools/target-${name}"))).append(
		Build.text("#!${shell}\nexec ${rustc_path} \"-L${std_libraries(target)}\" \"\$@\"\n", "build/tools/rustc"),
	).concat(std_input(target))
	match target {
		Host => compiler_files
		X64Musl => crossing(zig_name(target), "")
		Arm64Linux => crossing(zig_name(target), "")
		Android({ cpu, api, .. }) => {
			sysroot = Build.input_path("${ndk_path}/sysroot/usr")
			objects = "${sysroot}/lib/${triple_of(target)}/${api.to_str()}"
			paths = "include_dir=${sysroot}/include\nsys_include_dir=${sysroot}/include/${triple_of(target)}\ncrt_dir=${objects}\nmsvc_lib_dir=\nkernel32_lib_dir=\ngcc_dir=${objects}\ndarwin_sdk_dir=\n"
			crossing("${cpu_name(cpu)}-linux-android.${api.to_str()}", "ZIG_LIBC=${compiler("libc.txt")} ").append(Build.text(paths, "build/tools/libc.txt")).concat(ndk_input(target))
		}
	}
}

## The C++ standard library that Zig supplies, with all that it needs in one
## archive, for crates whose scripts compile C++.
cxx_library = "c++"

standard_cxx : Target -> Build(Build.Built)
standard_cxx = |target| Oils.task(
	if (target == Arm64Linux or target == X64Musl) "//cargo:libc++:${triple_of(target)}" else "//cargo:libc++",
	"cargo",
	Run({
		toolchain,
		argv: [
			shell,
			"-ec",
			Str.join_with(
				[
					"/zig c++ -target ${zig_name(target)} -O2 -s main.cc -o /tmp/main",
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

## How many compilers a script may run at once, as the `cc` crate does. It is
## the same on every machine, or CI could not share what a script wrote. A
## script that the build waits for keeps the CPU, and any other gives way.
script_jobs = "8"

script_directory : Crate -> Str
script_directory = |crate| "build/${crate.member}-${crate.version}/out"

run_script : Conditions, Crate, Crate, List(Crate), List(Directives) -> Build.Action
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
		argv: [shell, "-c", resolving_links, Build.input_path("build/${program.output}")],
		env: script_env.concat(package_env(crate)).concat(compilers_for(crate.target)).concat([
			{ name: "OUT_DIR", value: Build.input_path(out) },
			{ name: "TARGET", value: triple_of(crate.target) },
			{ name: "HOST", value: triple },
			{ name: "NUM_JOBS", value: script_jobs },
			{ name: "OPT_LEVEL", value: profile.opt_level },
			{ name: "DEBUG", value: if (profile.debuginfo == "0") "false" else "true" },
			{ name: "CARGO_CFG_FEATURE", value: Str.join_with(crate.unit.features, ",") },
			{ name: "PROFILE", value: if (profile.name == "dev" or profile.name == "test") "debug" else "release" },
			{ name: "RUSTC", value: if (crate.target == Host) "rustc" else compiler("rustc") },
			{ name: "RUSTDOC", value: "rustdoc" },
			{ name: "CARGO_ENCODED_RUSTFLAGS", value: Str.join_with([linker].concat(if (crate.target == Host) host_link(Bool.True) else []).map(|option| "-C\u(1f)${option}"), "\u(1f)") },
		]).concat(links).concat(if (crate.target == Host) cfg.host else cfg.target).concat(crate.unit.features.map(|feature| { name: "CARGO_FEATURE_${env_name(feature)}", value: "1" })).concat(passed),
		inputs: crate.sources.append(Artifact({ producer: program.task, output: program.output, path: "build/${program.output}", overlay: Bool.False })).concat(named).concat(compiler_files_for(crate.target)).concat(script_outputs(runs)),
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

	## Conditions that the crate may test, which only lints look at.
	checks : List(Str),
	libraries : List(Str),
	searches : List(Str),
	link_args : List({ to : [Every, Programs, SharedLibrary, Program(Str)], value : Str }),
	env : List(Build.Env),
	metadata : List(Build.Env),
}

parse_directives : Str -> Try(Directives, Str)
parse_directives = |printed| printed.replace_each("\r\n", "\n").split_on("\n").fold_try(
	{ flags: [], checks: [], libraries: [], searches: [], link_args: [], env: [], metadata: [] },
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
					Ok({ before, after: arg }) => Ok({ ..told, link_args: told.link_args.append({ to: Program(before), value: arg }) })
					Err(_) => Err("a build script printed an invalid ${line}")
				}
				"rustc-link-arg" => Ok({ ..told, link_args: told.link_args.append({ to: Every, value }) })
				"rustc-link-arg-bins" => Ok({ ..told, link_args: told.link_args.append({ to: Programs, value }) })
				"rustc-cdylib-link-arg" => Ok({ ..told, link_args: told.link_args.append({ to: SharedLibrary, value }) })
				# Six reruns a script when any of its declared inputs change.
				_ if key.starts_with("rerun-if-") or key == "warning" => Ok(told)
				"rustc-check-cfg" => Ok({ ..told, checks: told.checks.concat(["--check-cfg", value]) })
				"metadata" if line.starts_with("cargo::") => match value.split_first("=") {
					Ok({ before, after: given }) => Ok({ ..told, metadata: told.metadata.append({ name: before, value: given }) })
					Err(_) => Err("a build script printed an invalid ${line}")
				}
				"error" if line.starts_with("cargo::") => Err("a build script failed: ${value}")
				_ if key.starts_with("rustc-link-arg-") => Ok(told)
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

## OSH, which runs this library's own scripts, whatever shell the toolchain has.
shell = Oils.osh

## `Oils.task` for a step whose log matters only if it fails. `Build.quiet` marks
## every task of a build, and the one that compiles the shell must stay as other
## steps name it.
quietly : Str, Build.Action -> Build(Build.Built)
quietly = |name, action| Oils.with_shell(action).and_then(|shelled| Build.task(name, "cargo", shelled).quiet())

## Keeps what a command prints in the output `log`, and shows it on failure.
logged : List(Str) -> List(Str)
logged = |argv| [shell, "-c", "\"\$@\" >/tmp/out/log 2>&1 || { /bin/cat /tmp/out/log; exit 1; }", "six"].concat(argv)

run_tests : Crate, List(Crate), List(Directives) -> Build.Action
run_tests = |crate, runs, told| RunIn({
	directory: crate.directory,
	stdout: "log",
	toolchain,
	argv: [shell, "-c", "exec \"\$0\" --color always 2>&1", Build.input_path("build/test")],
	env: tool_env.concat(package_env(crate)).concat(out_directory(runs)).concat(told.take_first(runs.len()).map(|asked| asked.env).join()).concat(if (crate.covered) [{ name: "LLVM_PROFILE_FILE", value: Build.output_path("profile/%m.profraw") }] else []),
	inputs: crate.sources.concat(script_outputs(runs)).append(Artifact({ producer: crate.task, output: crate.output, path: "build/test", overlay: Bool.False })),
	outputs: if (crate.covered) [Build.output("profile", "profile")] else [],
})

out_directory : List(Crate) -> List(Build.Env)
out_directory = |runs| match runs {
	[run, ..] => [{ name: "OUT_DIR", value: Build.input_path(script_directory(run)) }]
	[] => []
}

## Where the crates that use a library find the directory that holds it.
library_place : Crate -> Str
library_place = |crate| "deps/${crate.member}-${crate.version}"

library_file : Crate -> Str
library_file = |crate| "${library_place(crate)}/${crate.output.drop_prefix("library/")}"

## `told` holds what the crate's own scripts, `runs`, printed, followed by the
## scripts of the libraries it links.
rustc : [Rustc, Clippy(List(Str)), Rustdoc], Crate, List({ name : Str, crate : Crate }), List(Crate), List(Crate), List(Crate), List(Directives) -> Build.Action
rustc = |tool, crate, externs, linked, runs, inherited, told| {
	unit = crate.unit
	own = told.take_first(runs.len())
	# Like Cargo, do not let a dependency's lints fail or clutter the build. Only
	# Cargo knows which conditions a crate declares, so rustc cannot check them.
	lints = if (crate.from == Registry) ["--cap-lints", "allow"] else ["--allow", "unexpected_cfgs"]
	profile = unit.profile
	# A macro and a shared library start no program.
	host = if (links_here(crate)) host_link(crate.kind != ProcMacro and crate.kind != SharedLib) else []
	codegen = [linker].concat(host).concat([
		"metadata=${crate.member}-${crate.version}",
		"opt-level=${profile.opt_level}",
		"debug-assertions=${switch(profile.debug_assertions)}",
		"overflow-checks=${switch(profile.overflow_checks)}",
		"panic=${profile.panic}",
		"strip=${profile.strip}",
	]).append("debuginfo=${profile.debuginfo}").concat(crate.lto).concat(number("codegen-units", profile.codegen_units))
	(crate_type, kind_flags, kind_inputs) = match crate.kind {
		Lib => ("lib", [], [])
		StaticLib => ("staticlib", [], [])
		SharedLib => ("cdylib", android_link(crate.target), ndk_input(crate.target))
		ProcMacro => ("proc-macro", ["-Cprefer-dynamic", "--extern", "proc_macro"], [])
		_ => ("bin", [], [])
	}
	# Cargo links a package's native libraries into its library, if it has one.
	has_library = crate.package_info.builds.any(|{ kind }| kind.any(|name| name == "lib" or name == "rlib" or name == "proc-macro"))
	in_library = unit.target.kind != ["bin"] and unit.target.kind != ["example"] and unit.target.kind != ["test"]
	natives = if (has_library and !in_library) [] else own.map(|{ libraries, .. }| libraries).join()
	link_args = if (crate.kind == Lib or crate.kind == StaticLib) [] else own.map(|asked| asked.link_args).join().keep_if(
		|{ to, .. }| match to {
			Every => Bool.True
			Programs => crate.kind != SharedLib
			SharedLibrary => crate.kind == SharedLib
			Program(name) => crate.kind != SharedLib and name == unit.target.name
		},
	).map(|{ value, .. }| "-Clink-arg=${value}")
	common = ["--color=always", "--crate-name", crate.name, "--edition", unit.target.edition].concat(linked.map(|library| "-Ldependency=${library_place(library)}")).concat(unit.features.map(|feature| ["--cfg", "feature=\"${feature}\""]).join()).concat(externs.map(|{ name, crate: library }| ["--extern", "${name}=${library_file(library)}"]).join()).concat(own.map(|{ flags, .. }| flags).join()).concat(told.map(|{ searches, .. }| searches).join())
	foreign = target_flags(crate.target).concat(std_flags(crate.target))
	# Like Cargo, name a downloaded crate's file in full. A script may use its
	# `file!()` to find others, and does not run where rustc does.
	source = if (crate.from == Registry) unit.target.src_path else unit.target.src_path.drop_prefix(Build.input_path(""))
	compiled = |emit, levels| ["--crate-type", crate_type, "--emit=${emit}"].concat(common).concat(codegen.map(|option| "-C${option}")).concat(kind_flags).concat(if (crate.covered) ["-Cinstrument-coverage", "--cfg", "coverage"] else []).concat(if (unit.mode == "test") ["--test"] else []).concat(natives).concat(link_args).concat(foreign).concat(levels)
	(argv, outputs) = match tool {
		Rustc if crate.kind == Lib or crate.kind == SharedLib or crate.kind == ProcMacro => ([rustc_path].concat(compiled("link", lints)).concat(["-o", library_file(crate), source]), [Build.tree("library", library_place(crate))])
		Rustc => ([rustc_path].concat(compiled("link", lints)).concat(["-o", Build.output_path(crate.output), source]), [Build.output(crate.output, crate.output)])
		Clippy(levels) => (logged(["/usr/local/bin/clippy-driver"].concat(compiled("metadata", levels.concat(own.map(|{ checks, .. }| checks).join()).concat(["-D", "warnings"]))).concat(["--out-dir", "/tmp", source])), [Build.output("log", "log")])
		Rustdoc => (logged(["/usr/local/bin/rustdoc", "--test", "--test-args", "--color=always", "--crate-type", "lib"].concat(common).concat([linker].concat(host).concat(crate.lto).map(|option| "-C${option}")).concat(foreign).append(source)), [Build.output("log", "log")])
	}
	Run({
		toolchain,
		argv,
		env: tool_env.append({ name: "CARGO_CRATE_NAME", value: crate.name }).concat(package_env(crate)).concat(if (crate.kind == Bin) [{ name: "CARGO_BIN_NAME", value: unit.target.name }] else []).concat(out_directory(runs)).concat(own.map(|asked| asked.env).join()),
		inputs: crate.sources.concat(kind_inputs).concat(if (links_here(crate)) [host_libraries] else []).concat(std_input(crate.target)).concat(linked.map(|library| Artifact({ producer: library.task, output: "library", path: library_place(library), overlay: Bool.False }))).concat(script_outputs(runs.concat(inherited))),
		outputs,
	})
}

switch : Bool -> Str
switch = |on| if (on) "on" else "off"

number : Str, Try(U32, [Null]) -> List(Str)
number = |option, value| match value {
	Ok(n) => ["${option}=${n.to_str()}"]
	Err(Null) => []
}
