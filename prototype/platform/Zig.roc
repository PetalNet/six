import Build

## Builds Zig, C and assembly sources with the pinned Zig toolchain.
Zig := [].{
	Optimize : [Debug, Safe, Fast, Small]

	## What a program runs on.
	Target : [X64Linux, Arm64Linux, X64Windows, Arm64Windows]

	## What Zig calls a target, for `zig cc -target`.
	triple : Target -> Str
	triple = |target| match target {
		X64Linux => "x86_64-linux-musl"
		Arm64Linux => "aarch64-linux-musl"
		X64Windows => "x86_64-windows-gnu"
		Arm64Windows => "aarch64-windows-gnu"
	}

	## The target that Zig calls that.
	from_triple : Str -> Try(Target, [UnknownTarget])
	from_triple = |name| [X64Linux, Arm64Linux, X64Windows, Arm64Windows].find_first(|one| Zig.triple(one) == name).map_err(|_| UnknownTarget)

	## A static library or object that some task built, in any language.
	Linked : { built : Build.Built, output : Str }

	## `main` and `sources` are paths under `root`. `main` is compiled, and may
	## import or include the files and directories in `sources`. `extra` lists
	## more files to compile, each of them also covered by `sources` or `inputs`.
	## `system` names libraries that Zig supplies, such as `c`.
	Spec : {
		name : Str,
		group : Str,
		root : Str,
		main : Str,
		sources : List(Str),
		inputs : List(Build.Input),
		extra : List(Str),
		link : List(Linked),
		system : List(Str),
		optimize : Optimize,

		## The file to build, and the name of the task's output.
		output : Str,
	}

	executable : Spec -> Build(Build.Built)
	executable = |spec| compile(spec.name, "build-exe", spec, spec.output, [])

	## A static library for programs in any language to link. It holds what the
	## compiler expects at run time, but not the libraries in `link`.
	library : Spec -> Build(Build.Built)
	library = |spec| {
		object = "${spec.output}.o"

		# `zig build-lib` names members after a random temporary directory, so
		# archive one object instead.
		compile("${spec.name}:object", "build-obj", spec, object, ["-fPIC", "-fcompiler-rt"]).and_then(
			|built| Build.task(
				spec.name,
				spec.group,
				Run({
					toolchain,
					argv: [zig, "ar", "rcsD", Build.output_path(spec.output), object],
					env,
					inputs: [Build.artifact(built, object, object)],
					outputs: [Build.output(spec.output, spec.output)],
				}),
			),
		)
	}

	## Runs the project's own `zig build` in `root` and keeps files that it
	## installs. An output's `path` is relative to the install prefix. Pass
	## `portable` in `options` when build.zig offers the standard target options,
	## or the result depends on this machine's CPU. The project cannot download
	## packages.
	project : {
		name : Str,
		group : Str,
		root : Str,
		sources : List(Str),
		inputs : List(Build.Input),
		options : List(Str),
		outputs : List(Build.Output),
	} -> Build(Build.Built)
	project = |spec| build_runner.and_then(
		|runner| Build.task(
			spec.name,
			spec.group,
			Run({
				toolchain,
				argv: [zig, "build", "--prefix", Build.output_path("prefix"), "--cache-dir", "/tmp/cache"].concat(spec.options),
				env: project_env,
				inputs: spec.sources.map(|path| Build.source("${spec.root}/${path}", path)).concat(spec.inputs).append(Build.artifact(runner, "cache", shared_cache)),
				outputs: spec.outputs.map(|output| { ..output, path: "prefix/${output.path}" }),
			}),
		),
	)

	portable : List(Str)
	portable = ["-Dtarget=x86_64-linux-musl", "-Dcpu=baseline"]
}

shared_cache = "zig-global-cache"

project_env = env.append({ name: "ZIG_GLOBAL_CACHE_DIR", value: Build.input_path(shared_cache) })

## `zig build` first compiles its own build runner, which takes over a minute.
## An empty project does that once for every project. Its parsed sources are a
## separate output, since they are large and save later builds nothing.
build_runner : Build(Build.Built)
build_runner = Build.task(
	"//zig:build-runner",
	"zig",
	Run({
		toolchain,
		argv: [zig, "build", "--cache-dir", "/tmp/cache"],
		env: project_env,
		inputs: [Build.text("pub fn build(_: *@import(\"std\").Build) void {}\n", "build.zig")],
		outputs: [Build.mounted("cache", shared_cache), Build.mounted("parsed", "${shared_cache}/z")],
	}),
)

toolchain = "bootstrap.lock"

zig = "/zig"

env = [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }]

compile : Str, Str, Zig.Spec, Str, List(Str) -> Build(Build.Built)
compile = |name, command, spec, output, flags| {
	mode = match spec.optimize {
		Debug => "debug"
		Safe => "safe"
		Fast => "fast"
		Small => "small"
	}
	linked = if (command == "build-obj") [] else spec.link
	Build.task(
		name,
		spec.group,
		Run({
			toolchain,
			argv: [zig, command, spec.main].concat(spec.extra).concat(linked.map(|{ output: file, .. }| "link/${file}")).concat(spec.system.map(|library| "-l${library}")).concat(flags).concat([
				"-target",
				"x86_64-linux-musl",
				"-mcpu=baseline",
				"-O",
				mode,

				# Zig numbers constants as its threads reach them, so more than one
				# gives a different file each time.
				"-j1",
				"--cache-dir",
				"/tmp/cache",
				"--global-cache-dir",
				"/tmp/cache",
				"-femit-bin=${Build.output_path(output)}",
			]),
			env,
			inputs: [spec.main].concat(spec.sources).map(|path| Build.source("${spec.root}/${path}", path)).concat(spec.inputs).concat(linked.map(|{ built, output: file }| Build.artifact(built, file, "link/${file}"))),
			outputs: [Build.output(output, output)],
		}),
	)
}
