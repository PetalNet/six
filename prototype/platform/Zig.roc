import Build
import "libc.zig" as libc_source : Str

## Builds Zig, C and assembly sources with the pinned Zig toolchain.
Zig := [].{
	Optimize : [Debug, Safe, Fast, Small]

	## What Zig calls a target, for `zig cc -target`.
	triple : Build.Target -> Str
	triple = |target| match target {
		X64Linux => "x86_64-linux-musl"
		Arm64Linux => "aarch64-linux-musl"
		X64Windows => "x86_64-windows-gnu"
		Arm64Windows => "aarch64-windows-gnu"
	}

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
	## installs. An output's `path` is relative to the install prefix. When
	## build.zig offers the standard target options, pass
	## `portable(target)` in `options`, with the target from `Build.targeted`, or
	## the result is for this machine's CPU. The project cannot download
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

	## A C program that `Zig.c_program` compiles.
	C := {
		name : Str,
		group : Str,

		## The C files to compile, each of them among `inputs`.
		files : List(Str),
		inputs : List(Build.Input),

		## More flags of `zig cc`, such as `-DNDEBUG`, `-Iinclude` or `-lm`. They
		## come after `-O2`, so `-Os` replaces it.
		flags : List(Str) ?? [],

		## Where other people's code among `inputs` comes from, as in `Build.from`.
		from : List(Str) ?? [],

		## The program's file, and the name of the task's output.
		output : Str,
	}

	## Compiles and links a C program.
	c_program : C -> Build(Build.Built)
	c_program = |{ name, group, files, inputs, flags, from, output }| Build.targeted.and_then(
		|target| {
			for_target = ["-target", Zig.triple(target)]
			action = Run({
				toolchain,
				argv: [zig, "cc"].concat(for_target).append("-O2").concat(flags).concat(files).concat(["-o", Build.output_path(output)]),
				env,
				inputs,
				outputs: [Build.output(output, output)],
			})
			choosing = ["-s", "-Os", "-pie", "-shared", "-lc++"].keep_if(|flag| flags.contains(flag))

			# Only this task compiles the code in `from`, and not the one for the C
			# library, which other programs share.
			Zig.with_libc(action, for_target.concat(choosing)).and_then(|linking| Build.task(name, group, linking).from(from))
		},
	)

	## Lets an action's command, such as `/zig cc`, link the C library that Zig
	## supplies without compiling it first, which takes half a minute. One task does
	## that for every action with the same toolchain and `flags`.
	##
	## Those are the flags of `zig cc` that choose the library: `-target` with its
	## value, and any of `-s`, `-Os`, `-pie`, `-shared` and `-lc++` that the
	## command has too. Zig compiles what it does not find, so wrong flags cost
	## time, and can give a different file each time.
	with_libc : Build.Action, List(Str) -> Build(Build.Action)
	with_libc = |action, flags| {
		argv = |command| [Build.input_path("${libc_cache}/libc.exe"), "with", "/lib"].concat(command)
		envs = |own| own.append({ name: "ZIG_GLOBAL_CACHE_DIR", value: Build.input_path(libc_cache) })
		inputs = |own, built| own.append(Build.artifact(built, "libc", libc_cache))
		match action {
			Run(spec) => libc(spec.toolchain, flags).map(|built| Run({ ..spec, argv: argv(spec.argv), env: envs(spec.env), inputs: inputs(spec.inputs, built) }))
			Capture(spec) => libc(spec.toolchain, flags).map(|built| Capture({ ..spec, argv: argv(spec.argv), env: envs(spec.env), inputs: inputs(spec.inputs, built) }))
			RunIn(spec) => libc(spec.toolchain, flags).map(|built| RunIn({ ..spec, argv: argv(spec.argv), env: envs(spec.env), inputs: inputs(spec.inputs, built) }))
			RunAgain(spec) => libc(spec.toolchain, flags).map(|built| RunAgain({ ..spec, argv: argv(spec.argv), env: envs(spec.env), inputs: inputs(spec.inputs, built) }))
		}
	}

	portable : Build.Target -> List(Str)
	portable = |target| ["-Dtarget=${Zig.triple(target)}", "-Dcpu=baseline"]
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

libc_cache = "zig-libc"

## `libc.zig` says why this takes a program of its own.
libc : Str, List(Str) -> Build(Build.Built)
libc = |lock, flags| {
	named = if (lock == toolchain) "" else " of ${lock.replace_each("\n", " ")}"
	Build.task(
		"//zig:libc${named} ${Str.join_with(flags, " ")}",
		"zig",
		Run({
			toolchain: lock,
			argv: [zig, "run", "libc.zig", "--cache-dir", "/tmp/cache", "--global-cache-dir", "/tmp/cache", "--", "make", zig].concat(flags),
			env: env.concat([{ name: "ZIG_LOCAL_CACHE_DIR", value: "/tmp/cache" }, { name: "ZIG_GLOBAL_CACHE_DIR", value: Build.input_path(libc_cache) }]),
			inputs: [Build.text(libc_source, "libc.zig")],
			outputs: [Build.mounted("libc", libc_cache)],
		}),
	)
}

toolchain = "bootstrap.lock"

zig = "/zig"

env = [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }, { name: "CLICOLOR_FORCE", value: "1" }]

compile : Str, Str, Zig.Spec, Str, List(Str) -> Build(Build.Built)
compile = |name, command, spec, output, flags| {
	mode = match spec.optimize {
		Debug => "debug"
		Safe => "safe"
		Fast => "fast"
		Small => "small"
	}
	linked = if (command == "build-obj") [] else spec.link
	Build.targeted.and_then(
		|target| {
			action = Run({
				toolchain,
				argv: [zig, command, spec.main].concat(spec.extra).concat(linked.map(|{ output: file, .. }| "link/${file}")).concat(spec.system.map(|library| "-l${library}")).concat(flags).concat([
					"-target",
					Zig.triple(target),
					"-mcpu=baseline",
					"-O",
					mode,

					# Zig numbers constants as its threads reach them, so more than one
					# gives a different file each time.
					"-j1",
					"--cache-dir",
					"/tmp/cache",
					"-femit-bin=${Build.output_path(output)}",
				]),
				env,
				inputs: [spec.main].concat(spec.sources).map(|path| Build.source("${spec.root}/${path}", path)).concat(spec.inputs).concat(linked.map(|{ built, output: file }| Build.artifact(built, file, "link/${file}"))),
				outputs: [Build.output(output, output)],
			})
			needs_libc = command == "build-exe" and spec.system.contains("c")
			libc_flags = ["-target", Zig.triple(target)].concat(if (spec.optimize == Small) ["-Os"] else []).concat(spec.system.drop_if(|library| library == "c").map(|library| "-l${library}"))
			(if (needs_libc) Zig.with_libc(action, libc_flags) else Build.ready(action)).and_then(|chosen| Build.task(name, spec.group, chosen))
		},
	)
}
