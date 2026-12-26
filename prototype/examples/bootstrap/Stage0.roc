import pf.Build

## Builds the tools of [stage0-posix](https://github.com/oriansj/stage0-posix)
## 1.9.1 for x86 from its 181-byte seed, as the full-source bootstraps of Guix
## and live-bootstrap do. Each command of its scripts is one action, which sees
## the files that it names and nothing else.
Stage0 := [].{

	## Every action, and the downloads that they read.
	builds : List(Build(Build.Built))
	builds = repositories.map(fetch).concat(commands.map(run)).concat(extras.map(extra)).concat([Stage0.answers])

	## Checks the tools against the hashes that stage0-posix publishes, with the
	## `sha256sum` among them, as its own script does at the end.
	answers : Build(Build.Built)
	answers = Build.task(
		"//stage0:answers",
		"stage0",
		Capture({
			toolchain: Build.no_toolchain,
			argv: ["./x86/bin/sha256sum", "-c", "x86.answers"],
			env: [],
			inputs: [input("x86.answers")].concat(Stage0.answered.map(|name| input("x86/bin/${name}"))),
			output: "answers",
		}),
	)

	## The programs that `x86.answers` has hashes for.
	answered : List(Str)
	answered = ["blood-elf", "catm", "chmod", "cp", "get_machine", "hex2", "kaem", "M1", "M2-Mesoplanet", "M2-Planet", "match", "mkdir", "replace", "rm", "sha256sum", "ungz", "unbz2", "unxz", "untar"]

	## A file of stage0-posix's tree at `path`: one that the chain made, such as
	## `x86/bin/kaem`, or a source, such as `M2libc/x86/x86_defs.M1`.
	file : Str, Str -> Build.Input
	file = |name, path| if name.starts_with("x86/artifact/") or name.starts_with("x86/bin/") {
		Build.artifact({ producer: task(name.drop_prefix("x86/")) }, base(name), path)
	} else {
		parts = name.split_on("/")
		(_, repository, _) = repositories.find_first(|(directory, _, _)| directory == (parts.first() ?? "")) ?? ("", "stage0-posix", "")
		inside = if (repository == "stage0-posix") name else Str.join_with(parts.drop_first(1), "/")
		Build.artifact({ producer: "//stage0:source/${repository}" }, if (inside == "") "source" else "source/${inside}", path)
	}

	## Compiles the C program `file` with M2-Mesoplanet, which reads M2libc and
	## starts M2-Planet, blood-elf, M1 and hex2 from its `PATH`.
	compile : { name : Str, group : Str, file : Str, inputs : List(Build.Input), output : Str } -> Build(Build.Built)
	compile = |{ name, group, file: path, inputs, output }| Build.task(
		name,
		group,
		Run({
			toolchain: Build.no_toolchain,
			argv: ["./x86/bin/M2-Mesoplanet", "--operating-system", "Linux", "--architecture", "x86", "-f", path, "-o", Build.output_path(output)],
			env: [{ name: "M2LIBC_PATH", value: "./M2libc" }, { name: "PATH", value: "./x86/bin" }, { name: "TMPDIR", value: "/tmp" }],
			inputs: ["x86/bin/M2-Mesoplanet", "x86/bin/M2-Planet", "x86/bin/blood-elf", "x86/bin/M1", "x86/bin/hex2", "M2libc"].map(input).concat(inputs),
			outputs: [Build.output(output, output)],
		}),
	)

	## Unpacks the `.tar.bz2` that `archive` fetched as a file, with `unbz2` and
	## `untar`. Six unpacks only `.tar.gz`. The output `source` has the
	## archive's entries.
	unpack : { name : Str, group : Str, archive : Build.Built } -> Build(Build.Built)
	unpack = |{ name, group, archive }| Build.task(
		name,
		group,
		Run({
			toolchain: Build.no_toolchain,
			argv: ["./bin/kaem", "--verbose", "--strict", "--file", "unpack.kaem"],
			env: [{ name: "PATH", value: "/tmp/work/bin" }],
			inputs: [
				Stage0.file("x86/bin/kaem", "bin/kaem"),
				Stage0.file("x86/bin/unbz2", "bin/unbz2"),
				Stage0.file("x86/bin/untar", "bin/untar"),
				Build.artifact(archive, "source", "archive.tar.bz2"),
				Build.text("unbz2 --file archive.tar.bz2 --output archive.tar\ncd source\nuntar --file ../archive.tar\n", "unpack.kaem"),
			],
			outputs: [Build.mounted("source", "source")],
		}),
	)
}

## The repositories that stage0-posix 1.9.1 holds as submodules, by where they
## are in its tree and at its commits. Its release has one archive of them all,
## which GitHub serves through a redirect.
repositories : List((Str, Str, Str))
repositories = [
	("", "stage0-posix", "45d90f5955b6907dc6cdea9ebafce558359edcd3"),
	("M2-Mesoplanet", "M2-Mesoplanet", "4b011a85da73a7c97212468d41f17e806ba99547"),
	("M2-Planet", "M2-Planet", "bd2fe4b0659fd0ad3f476a5ad0ef801bd134665d"),
	("M2libc", "M2libc", "68a23cfd05d5a355ba7a30c770d684cbe86fcc4e"),
	("bootstrap-seeds", "bootstrap-seeds", "cedec6b8066d1db229b6c77d42d120a23c6980ed"),
	("mescc-tools", "mescc-tools", "5adfbf3364261a77109878a56b100aeeb6ef9ac4"),
	("mescc-tools-extra", "mescc-tools-extra", "a151c245e512076971a3c85bb1502cf92cfa83b6"),
	("x86", "stage0-posix-x86", "3b9c2bb6d4155e4f2e5f642b5e0f59255dfc5934"),
]

fetch : (Str, Str, Str) -> Build(Build.Built)
fetch = |(_, repository, commit)| Build.fetch({
	name: "//stage0:source/${repository}",
	group: "source",
	url: "https://codeload.github.com/oriansj/${repository}/tar.gz/${commit}",
	digest: Locked,
	unpack: TarGz({ strip: 1 }),
})

task : Str -> Str
task = |made| "//stage0:${made}"

base : Str -> Str
base = |path| path.split_on("/").last() ?? path

input : Str -> Build.Input
input = |name| Stage0.file(name, name)

## Runs a command from the root of stage0-posix's tree. A word that starts with
## `./` is a file there, and `./x86/MADE` is the one that the command writes.
run : (Str, Str, List(Str)) -> Build(Build.Built)
run = |(stage, made, lines)| {
	words = lines.map(|line| line.split_on(" ")).join().drop_if(|word| word == "")
	written = "./x86/${made}"
	Build.task(
		task(made),
		stage,
		Run({
			toolchain: Build.no_toolchain,
			argv: words.map(|word| if (word == written) Build.output_path(base(made)) else word),
			env: [],
			inputs: words.map(|word| if (word == written or !word.starts_with("./")) [] else [input(word.drop_prefix("./"))]).join(),
			outputs: [Build.output(base(made), base(made))],
		}),
	)
}

## The commands of `x86/mescc-tools-seed-kaem.kaem`, `mescc-tools-mini-kaem.kaem`
## and `mescc-tools-full-kaem.kaem`, in their order: the stage, what the
## command makes under `x86`, and its lines.
commands : List((Str, Str, List(Str)))
commands = [
	# hex0
	("hex0", "artifact/hex0", ["./bootstrap-seeds/POSIX/x86/hex0-seed ./x86/hex0_x86.hex0 ./x86/artifact/hex0"]),
	# kaem-0
	("kaem-0", "artifact/kaem-0", ["./x86/artifact/hex0 ./x86/kaem-minimal.hex0 ./x86/artifact/kaem-0"]),
	# hex1
	("hex1", "artifact/hex1", ["./x86/artifact/hex0 ./x86/hex1_x86.hex0 ./x86/artifact/hex1"]),
	# hex2-0
	("hex2-0", "artifact/hex2-0", ["./x86/artifact/hex1 ./x86/hex2_x86.hex1 ./x86/artifact/hex2-0"]),
	# catm
	("catm", "artifact/catm", ["./x86/artifact/hex2-0 ./x86/catm_x86.hex2 ./x86/artifact/catm"]),
	# M0
	("M0", "artifact/M0.hex2", ["./x86/artifact/catm ./x86/artifact/M0.hex2 ./x86/ELF-i386.hex2 ./x86/M0_x86.hex2"]),
	("M0", "artifact/M0", ["./x86/artifact/hex2-0 ./x86/artifact/M0.hex2 ./x86/artifact/M0"]),
	# cc_x86
	("cc_x86", "artifact/cc_x86-0.hex2", ["./x86/artifact/M0 ./x86/cc_x86.M1 ./x86/artifact/cc_x86-0.hex2"]),
	("cc_x86", "artifact/cc_x86-1.hex2", ["./x86/artifact/catm ./x86/artifact/cc_x86-1.hex2 ./x86/ELF-i386.hex2 ./x86/artifact/cc_x86-0.hex2"]),
	("cc_x86", "artifact/cc_x86", ["./x86/artifact/hex2-0 ./x86/artifact/cc_x86-1.hex2 ./x86/artifact/cc_x86"]),
	# M2
	(
		"M2",
		"artifact/M2-0.c",
		[
			"./x86/artifact/catm ./x86/artifact/M2-0.c",
			"./M2libc/x86/linux/bootstrap.c",
			"./M2-Planet/cc.h",
			"./M2libc/bootstrappable.c",
			"./M2-Planet/cc_globals.c",
			"./M2-Planet/cc_reader.c",
			"./M2-Planet/cc_strings.c",
			"./M2-Planet/cc_types.c",
			"./M2-Planet/cc_emit.c",
			"./M2-Planet/cc_core.c",
			"./M2-Planet/cc_macro.c",
			"./M2-Planet/cc.c",
		],
	),
	("M2", "artifact/M2-0.M1", ["./x86/artifact/cc_x86 ./x86/artifact/M2-0.c ./x86/artifact/M2-0.M1"]),
	("M2", "artifact/M2-0-0.M1", ["./x86/artifact/catm ./x86/artifact/M2-0-0.M1 ./x86/x86_defs.M1 ./x86/libc-core.M1 ./x86/artifact/M2-0.M1"]),
	("M2", "artifact/M2-0.hex2", ["./x86/artifact/M0 ./x86/artifact/M2-0-0.M1 ./x86/artifact/M2-0.hex2"]),
	("M2", "artifact/M2-0-0.hex2", ["./x86/artifact/catm ./x86/artifact/M2-0-0.hex2 ./x86/ELF-i386.hex2 ./x86/artifact/M2-0.hex2"]),
	("M2", "artifact/M2", ["./x86/artifact/hex2-0 ./x86/artifact/M2-0-0.hex2 ./x86/artifact/M2"]),
	# blood-elf-0
	(
		"blood-elf-0",
		"artifact/blood-elf-0.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/x86/linux/bootstrap.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/stringify.c",
			"-f ./mescc-tools/blood-elf.c",
			"--bootstrap-mode",
			"-o ./x86/artifact/blood-elf-0.M1",
		],
	),
	("blood-elf-0", "artifact/blood-elf-0-0.M1", ["./x86/artifact/catm ./x86/artifact/blood-elf-0-0.M1 ./M2libc/x86/x86_defs.M1 ./M2libc/x86/libc-core.M1 ./x86/artifact/blood-elf-0.M1"]),
	("blood-elf-0", "artifact/blood-elf-0.hex2", ["./x86/artifact/M0 ./x86/artifact/blood-elf-0-0.M1 ./x86/artifact/blood-elf-0.hex2"]),
	("blood-elf-0", "artifact/blood-elf-0-0.hex2", ["./x86/artifact/catm ./x86/artifact/blood-elf-0-0.hex2 ./M2libc/x86/ELF-x86.hex2 ./x86/artifact/blood-elf-0.hex2"]),
	("blood-elf-0", "artifact/blood-elf-0", ["./x86/artifact/hex2-0 ./x86/artifact/blood-elf-0-0.hex2 ./x86/artifact/blood-elf-0"]),
	# M1-0
	(
		"M1-0",
		"artifact/M1-macro-0.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/x86/linux/bootstrap.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/stringify.c",
			"-f ./mescc-tools/M1-macro.c",
			"--bootstrap-mode",
			"--debug",
			"-o ./x86/artifact/M1-macro-0.M1",
		],
	),
	("M1-0", "artifact/M1-macro-0-footer.M1", ["./x86/artifact/blood-elf-0 -f ./x86/artifact/M1-macro-0.M1 --little-endian -o ./x86/artifact/M1-macro-0-footer.M1"]),
	("M1-0", "artifact/M1-macro-0-0.M1", ["./x86/artifact/catm ./x86/artifact/M1-macro-0-0.M1 ./M2libc/x86/x86_defs.M1 ./M2libc/x86/libc-core.M1 ./x86/artifact/M1-macro-0.M1 ./x86/artifact/M1-macro-0-footer.M1"]),
	("M1-0", "artifact/M1-macro-0.hex2", ["./x86/artifact/M0 ./x86/artifact/M1-macro-0-0.M1 ./x86/artifact/M1-macro-0.hex2"]),
	("M1-0", "artifact/M1-macro-0-0.hex2", ["./x86/artifact/catm ./x86/artifact/M1-macro-0-0.hex2 ./M2libc/x86/ELF-x86-debug.hex2 ./x86/artifact/M1-macro-0.hex2"]),
	("M1-0", "artifact/M1-0", ["./x86/artifact/hex2-0 ./x86/artifact/M1-macro-0-0.hex2 ./x86/artifact/M1-0"]),
	# hex2-1
	(
		"hex2-1",
		"artifact/hex2_linker-0.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/x86/linux/sys/stat.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/hex2.h",
			"-f ./mescc-tools/hex2_linker.c",
			"-f ./mescc-tools/hex2_word.c",
			"-f ./mescc-tools/hex2.c",
			"--debug",
			"-o ./x86/artifact/hex2_linker-0.M1",
		],
	),
	("hex2-1", "artifact/hex2_linker-0-footer.M1", ["./x86/artifact/blood-elf-0 -f ./x86/artifact/hex2_linker-0.M1 --little-endian -o ./x86/artifact/hex2_linker-0-footer.M1"]),
	(
		"hex2-1",
		"artifact/hex2_linker-0.hex2",
		[
			"./x86/artifact/M1-0 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/hex2_linker-0.M1",
			"-f ./x86/artifact/hex2_linker-0-footer.M1",
			"-o ./x86/artifact/hex2_linker-0.hex2",
		],
	),
	("hex2-1", "artifact/hex2_linker-0-0.hex2", ["./x86/artifact/catm ./x86/artifact/hex2_linker-0-0.hex2 ./M2libc/x86/ELF-x86-debug.hex2 ./x86/artifact/hex2_linker-0.hex2"]),
	("hex2-1", "artifact/hex2-1", ["./x86/artifact/hex2-0 ./x86/artifact/hex2_linker-0-0.hex2 ./x86/artifact/hex2-1"]),
	# M1
	(
		"M1",
		"artifact/M1-macro-1.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/string.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/stringify.c",
			"-f ./mescc-tools/M1-macro.c",
			"--debug",
			"-o ./x86/artifact/M1-macro-1.M1",
		],
	),
	("M1", "artifact/M1-macro-1-footer.M1", ["./x86/artifact/blood-elf-0 -f ./x86/artifact/M1-macro-1.M1 --little-endian -o ./x86/artifact/M1-macro-1-footer.M1"]),
	(
		"M1",
		"artifact/M1-macro-1.hex2",
		[
			"./x86/artifact/M1-0 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/M1-macro-1.M1",
			"-f ./x86/artifact/M1-macro-1-footer.M1",
			"-o ./x86/artifact/M1-macro-1.hex2",
		],
	),
	(
		"M1",
		"bin/M1",
		[
			"./x86/artifact/hex2-1 --architecture x86",
			"--little-endian",
			"--base-address 0x8048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/M1-macro-1.hex2",
			"-o ./x86/bin/M1",
		],
	),
	# hex2
	(
		"hex2",
		"artifact/hex2_linker-2.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/x86/linux/sys/stat.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/hex2.h",
			"-f ./mescc-tools/hex2_linker.c",
			"-f ./mescc-tools/hex2_word.c",
			"-f ./mescc-tools/hex2.c",
			"--debug",
			"-o ./x86/artifact/hex2_linker-2.M1",
		],
	),
	("hex2", "artifact/hex2_linker-2-footer.M1", ["./x86/artifact/blood-elf-0 -f ./x86/artifact/hex2_linker-2.M1 --little-endian -o ./x86/artifact/hex2_linker-2-footer.M1"]),
	(
		"hex2",
		"artifact/hex2_linker-2.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/hex2_linker-2.M1",
			"-f ./x86/artifact/hex2_linker-2-footer.M1",
			"-o ./x86/artifact/hex2_linker-2.hex2",
		],
	),
	(
		"hex2",
		"bin/hex2",
		[
			"./x86/artifact/hex2-1 --architecture x86",
			"--little-endian",
			"--base-address 0x8048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/hex2_linker-2.hex2",
			"-o ./x86/bin/hex2",
		],
	),
	# kaem
	(
		"kaem",
		"artifact/kaem.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/string.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/Kaem/kaem.h",
			"-f ./mescc-tools/Kaem/variable.c",
			"-f ./mescc-tools/Kaem/kaem_globals.c",
			"-f ./mescc-tools/Kaem/kaem.c",
			"--debug",
			"-o ./x86/artifact/kaem.M1",
		],
	),
	("kaem", "artifact/kaem-footer.M1", ["./x86/artifact/blood-elf-0 -f ./x86/artifact/kaem.M1 --little-endian -o ./x86/artifact/kaem-footer.M1"]),
	(
		"kaem",
		"artifact/kaem.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/kaem.M1",
			"-f ./x86/artifact/kaem-footer.M1",
			"-o ./x86/artifact/kaem.hex2",
		],
	),
	(
		"kaem",
		"bin/kaem",
		[
			"./x86/bin/hex2 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/kaem.hex2",
			"--base-address 0x8048000",
			"-o ./x86/bin/kaem",
		],
	),
	# M2-Mesoplanet
	(
		"M2-Mesoplanet",
		"artifact/M2-Mesoplanet-1.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/sys/stat.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/string.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./M2-Mesoplanet/cc.h",
			"-f ./M2-Mesoplanet/cc_globals.c",
			"-f ./M2-Mesoplanet/cc_env.c",
			"-f ./M2-Mesoplanet/cc_reader.c",
			"-f ./M2-Mesoplanet/cc_spawn.c",
			"-f ./M2-Mesoplanet/cc_core.c",
			"-f ./M2-Mesoplanet/cc_macro.c",
			"-f ./M2-Mesoplanet/cc.c",
			"--debug",
			"-o ./x86/artifact/M2-Mesoplanet-1.M1",
		],
	),
	("M2-Mesoplanet", "artifact/M2-Mesoplanet-1-footer.M1", ["./x86/artifact/blood-elf-0 --little-endian -f ./x86/artifact/M2-Mesoplanet-1.M1 -o ./x86/artifact/M2-Mesoplanet-1-footer.M1"]),
	(
		"M2-Mesoplanet",
		"artifact/M2-Mesoplanet-1.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/M2-Mesoplanet-1.M1",
			"-f ./x86/artifact/M2-Mesoplanet-1-footer.M1",
			"-o ./x86/artifact/M2-Mesoplanet-1.hex2",
		],
	),
	(
		"M2-Mesoplanet",
		"bin/M2-Mesoplanet",
		[
			"./x86/bin/hex2 --architecture x86",
			"--little-endian",
			"--base-address 0x08048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/M2-Mesoplanet-1.hex2",
			"-o ./x86/bin/M2-Mesoplanet",
		],
	),
	# blood-elf
	(
		"blood-elf",
		"artifact/blood-elf-1.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/stringify.c",
			"-f ./mescc-tools/blood-elf.c",
			"--debug",
			"-o ./x86/artifact/blood-elf-1.M1",
		],
	),
	("blood-elf", "artifact/blood-elf-1-footer.M1", ["./x86/artifact/blood-elf-0 --little-endian -f ./x86/artifact/blood-elf-1.M1 -o ./x86/artifact/blood-elf-1-footer.M1"]),
	(
		"blood-elf",
		"artifact/blood-elf-1.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/blood-elf-1.M1",
			"-f ./x86/artifact/blood-elf-1-footer.M1",
			"-o ./x86/artifact/blood-elf-1.hex2",
		],
	),
	(
		"blood-elf",
		"bin/blood-elf",
		[
			"./x86/bin/hex2 --architecture x86",
			"--little-endian",
			"--base-address 0x08048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/blood-elf-1.hex2",
			"-o ./x86/bin/blood-elf",
		],
	),
	# get_machine
	(
		"get_machine",
		"artifact/get_machine.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./mescc-tools/get_machine.c",
			"--debug",
			"-o ./x86/artifact/get_machine.M1",
		],
	),
	("get_machine", "artifact/get_machine-footer.M1", ["./x86/bin/blood-elf --little-endian -f ./x86/artifact/get_machine.M1 -o ./x86/artifact/get_machine-footer.M1"]),
	(
		"get_machine",
		"artifact/get_machine.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/get_machine.M1",
			"-f ./x86/artifact/get_machine-footer.M1",
			"-o ./x86/artifact/get_machine.hex2",
		],
	),
	(
		"get_machine",
		"bin/get_machine",
		[
			"./x86/bin/hex2 --architecture x86",
			"--little-endian",
			"--base-address 0x08048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/get_machine.hex2",
			"-o ./x86/bin/get_machine",
		],
	),
	# M2-Planet
	(
		"M2-Planet",
		"artifact/M2-1.M1",
		[
			"./x86/artifact/M2 --architecture x86",
			"-f ./M2libc/sys/types.h",
			"-f ./M2libc/stddef.h",
			"-f ./M2libc/sys/utsname.h",
			"-f ./M2libc/x86/linux/unistd.c",
			"-f ./M2libc/x86/linux/fcntl.c",
			"-f ./M2libc/fcntl.c",
			"-f ./M2libc/ctype.c",
			"-f ./M2libc/stdlib.c",
			"-f ./M2libc/stdarg.h",
			"-f ./M2libc/stdio.h",
			"-f ./M2libc/stdio.c",
			"-f ./M2libc/bootstrappable.c",
			"-f ./M2-Planet/cc.h",
			"-f ./M2-Planet/cc_globals.c",
			"-f ./M2-Planet/cc_reader.c",
			"-f ./M2-Planet/cc_strings.c",
			"-f ./M2-Planet/cc_types.c",
			"-f ./M2-Planet/cc_emit.c",
			"-f ./M2-Planet/cc_core.c",
			"-f ./M2-Planet/cc_macro.c",
			"-f ./M2-Planet/cc.c",
			"--debug",
			"-o ./x86/artifact/M2-1.M1",
		],
	),
	("M2-Planet", "artifact/M2-1-footer.M1", ["./x86/bin/blood-elf --little-endian -f ./x86/artifact/M2-1.M1 -o ./x86/artifact/M2-1-footer.M1"]),
	(
		"M2-Planet",
		"artifact/M2-1.hex2",
		[
			"./x86/bin/M1 --architecture x86",
			"--little-endian",
			"-f ./M2libc/x86/x86_defs.M1",
			"-f ./M2libc/x86/libc-full.M1",
			"-f ./x86/artifact/M2-1.M1",
			"-f ./x86/artifact/M2-1-footer.M1",
			"-o ./x86/artifact/M2-1.hex2",
		],
	),
	(
		"M2-Planet",
		"bin/M2-Planet",
		[
			"./x86/bin/hex2 --architecture x86",
			"--little-endian",
			"--base-address 0x08048000",
			"-f ./M2libc/x86/ELF-x86-debug.hex2",
			"-f ./x86/artifact/M2-1.hex2",
			"-o ./x86/bin/M2-Planet",
		],
	),
]

## The programs of mescc-tools-extra, which `mescc-tools-extra.kaem` compiles
## with M2-Mesoplanet. That runs the four tools on its `PATH`.
extras : List(Str)
extras = ["sha256sum", "match", "mkdir", "untar", "ungz", "unbz2", "unxz", "catm", "cp", "chmod", "rm", "replace", "wrap"]

extra : Str -> Build(Build.Built)
extra = |name| Stage0.compile({ name: task("bin/${name}"), group: "mescc-tools-extra", file: "./mescc-tools-extra/${name}.c", inputs: [input("mescc-tools-extra/${name}.c")], output: name })
