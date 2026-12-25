import Build
import Zig

## Gives actions the shells of [Oils](https://oils.pub), which Six compiles from
## a pinned release: OSH runs sh and bash scripts, and YSH is Oils' own language.
Oils := [].{

	## The release that Six compiles.
	version : Str
	version = "0.38.0"

	## Where `with_shell` puts the shells. Either starts an action's `argv`, as
	## in `[Oils.osh, "-ec", script]`.
	osh : Str
	osh = Build.input_path("${directory}/osh")

	ysh : Str
	ysh = Build.input_path("${directory}/ysh")

	## The server that the release comes from. A build that chooses tasks from
	## data, and uses `with_shell` for them, names it in `Build.with_origins`.
	origin : Str
	origin = "https://oils.pub"

	## Lets an action's command run `Oils.osh` and `Oils.ysh`, whatever its
	## toolchain has. Oils brings only what a shell has built in, so the programs
	## that a script runs, such as `cp`, come from the toolchain.
	with_shell : Build.Action -> Build(Build.Action)
	with_shell = |action| Oils.program.map(
		|built| {
			inputs = |own| own.concat(["osh", "ysh"].map(|name| Build.artifact(built, output, "${directory}/${name}")))

			# Oils does not start without a home directory.
			envs = |own| if (own.any(|one| one.name == "HOME")) own else own.append({ name: "HOME", value: "/tmp" })
			match action {
				Run(spec) => Run({ ..spec, env: envs(spec.env), inputs: inputs(spec.inputs) })
				Capture(spec) => Capture({ ..spec, env: envs(spec.env), inputs: inputs(spec.inputs) })
				RunIn(spec) => RunIn({ ..spec, env: envs(spec.env), inputs: inputs(spec.inputs) })
				RunAgain(spec) => RunAgain({ ..spec, env: envs(spec.env), inputs: inputs(spec.inputs) })
			}
		},
	)

	## `Build.task`, for an action whose command runs `Oils.osh` or `Oils.ysh`.
	task : Str, Str, Build.Action -> Build(Build.Built)
	task = |name, group, action| Oils.with_shell(action).and_then(|shelled| Build.task(name, group, shelled))

	## Oils for the machine that builds, as the output `oils-for-unix`. The one
	## program is the shell that it is named after, `osh` or `ysh`. It needs no
	## other file, and has no line editing, which a terminal would want.
	##
	## It links musl, which cannot match bash's extended globs, such as
	## `@(a|b)`, so OSH refuses those.
	program : Build(Build.Built)
	program = source.and_then(
		|built| Zig.with_libc(
			Run({
				toolchain: "bootstrap.lock",

				# The release compiles its one C file as C++ too.
				argv: ["/zig", "cc"].concat(for_host).concat(["-O2", "-w", "-std=c++11", "-DMARK_SWEEP", "-DOPTIMIZED", "-Ioils", "-lc++", "-s", "-x", "c++"]).concat(files.map(|file| "oils/${file}")).concat(["-o", Build.output_path(output)]),
				env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
				inputs: [Build.artifact(built, "source", "oils"), Build.text(detected, "oils/_build/detected-cpp-config.h")],
				outputs: [Build.output(output, output)],
			}),
			for_host.concat(["-s", "-lc++"]),
		).and_then(|action| Build.task("//oils", "oils", action).from([url])),
	)
}

directory = ".six/oils"

output = "oils-for-unix"

url = "${Oils.origin}/download/oils-for-unix-${Oils.version}.tar.gz"

source : Build(Build.Built)
source = Build.fetch({
	name: "//oils:source",
	group: "oils",
	url,
	digest: Sha256("a33453722819b55ee552bfd7f3c2bab8f1940def55d5c8b46af16ce95bdf8803"),
	unpack: TarGz({ strip: 1 }),
})

## Actions run on the machine that builds, whatever the build's target is. The
## toolchain is that machine's, and the baseline makes the program the same for
## every CPU of its kind.
for_host = ["-target", "native-linux-musl", "-mcpu=baseline"]

## What the release's `configure` writes for musl, which has the functions that
## read the user database, and neither `FNM_EXTMATCH` nor `GLOB_PERIOD`.
detected : Str
detected =
	\\#define HAVE_FNM_EXTMATCH 0
	\\#define HAVE_GLOB_PERIOD 0
	\\#define GLOB_PERIOD 0
	\\#define HAVE_PWENT 1
	\\

## The files that the release's `_build/oils.sh` compiles.
files : List(Str)
files = [
	"_gen/bin/oils_for_unix.mycpp.cc",
	"_gen/bin/oils_for_unix.mycpp-main.cc",
	"_gen/bin/text_files.cc",
	"_gen/core/runtime.asdl.cc",
	"_gen/core/value.asdl.cc",
	"_gen/cpp/build_stamp.cc",
	"_gen/data_lang/nil8.asdl.cc",
	"_gen/display/pretty.asdl.cc",
	"_gen/frontend/arg_types.cc",
	"_gen/frontend/consts.cc",
	"_gen/frontend/help_meta.cc",
	"_gen/frontend/id_kind.asdl.cc",
	"_gen/frontend/signal.cc",
	"_gen/frontend/syntax.asdl.cc",
	"_gen/osh/arith_parse.cc",
	"_gen/ysh/grammar_tables.cc",
	"cpp/core.cc",
	"cpp/data_lang.cc",
	"cpp/fanos.cc",
	"cpp/fanos_shared.c",
	"cpp/frontend_flag_spec.cc",
	"cpp/frontend_match.cc",
	"cpp/frontend_pyreadline.cc",
	"cpp/libc.cc",
	"cpp/osh.cc",
	"cpp/osh_tdop.cc",
	"cpp/pgen2.cc",
	"cpp/pylib.cc",
	"cpp/stdlib.cc",
	"mycpp/bump_leak_heap.cc",
	"mycpp/gc_builtins.cc",
	"mycpp/gc_iolib.cc",
	"mycpp/gc_mops.cc",
	"mycpp/gc_mylib.cc",
	"mycpp/gc_str.cc",
	"mycpp/hash.cc",
	"mycpp/mark_sweep_heap.cc",
]
