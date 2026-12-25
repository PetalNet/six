import Stage0
import pf.Build

## Builds [GNU Mes](https://www.gnu.org/software/mes) 0.28 with the tools of
## `Stage0`, by the steps of live-bootstrap's `steps/mes-0.28/pass1.kaem`:
## M2-Planet compiles the Scheme interpreter `mes-m2`, which then runs the C
## compiler MesCC to compile Mes's C library.
Mes := [].{
	builds : List(Build(Build.Built))
	builds = [source, nyacc_source, nyacc, mescc_scm, Mes.checked].concat(m2_steps).concat(objects).concat(archives)

	## Compares what the steps made with live-bootstrap's hashes.
	checked : Build(Build.Built)
	checked = Build.task(
		"//mes:checksums",
		"mes",
		Capture({
			toolchain: Build.no_toolchain,
			argv: ["./sha256sum", "-c", "checksums"],
			env: [],
			inputs: [Stage0.file("x86/bin/sha256sum", "sha256sum"), Build.text(checksums, "checksums")].concat(installed("usr")),
			output: "checked",
		}),
	)

	## Runs MesCC, which leaves what it makes in the output `build`. It names the
	## strings of a program after the file that it writes, as it is on the
	## command line. To get live-bootstrap's bytes, that has to be a plain name,
	## so MesCC starts in `build`, and its arguments name other files from there:
	##
	## ```roc
	## Mes.mescc(["-c", "../main.c"], { name: "//main", group: "app", arena: "20000000", inputs: [config, main] })
	## ```
	##
	## The directory above has Mes's sources, with the libraries in `lib/x86-mes`.
	## The caller supplies `include/mes/config.h`.
	mescc : List(Str), { name : Str, group : Str, arena : Str, inputs : List(Build.Input) } -> Build(Build.Built)
	mescc = |arguments, { name, group, arena, inputs }| Build.task(
		name,
		group,
		RunIn({
			directory: "build",
			stdout: "log",
			toolchain: Build.no_toolchain,
			argv: [Build.input_path("bin/mes-m2"), "--no-auto-compile", "-e", "main", Build.input_path("bin/mescc.scm"), "--"].concat(arguments),
			env: env(arena),
			inputs: compiler.concat(inputs),
			outputs: [Build.mounted("build", "build")],
		}),
	)

	## The libraries that MesCC links, for `mescc`.
	libraries : List(Build.Input)
	libraries = built_libraries("lib/x86-mes")

	## A file or directory of Mes's sources, such as `lib/posix/getopt.c`.
	file : Str, Str -> Build.Input
	file = |name, path| Build.artifact({ producer: "//mes:source" }, "source/${name}", path)
}

## `mes-0.28.x86.checksums` of live-bootstrap, which installs to `/usr`.
checksums =
	\\45bfb48a68621eb91f7869460bc913642adb0dd9202f5e22b95d6fd92722c4c8  usr/bin/mes-m2
	\\761fe4fbbee5bfd45506ea8dbd0aeecfe8855159bd794e07fca1988109510170  usr/bin/mescc.scm
	\\234c264965116a24583dd569050adc766d7cc2da83b1db38085210f26031b70c  usr/lib/x86-mes/crt1.s
	\\494f184a87175abc485a898c250c3831b2b5dcf5aead46591e00b39d1c5529fc  usr/lib/x86-mes/crt1.o
	\\8afe05c3e1e8848b6f3e8de751524de5f69818eb8524659827918e3fddde3e1e  usr/lib/x86-mes/x86.M1
	\\28b254fead40753e9f4f098eeee5013784c42fa366ea47465e45a4eb64d2bae4  usr/lib/x86-mes/libmescc.s
	\\1eee93e8321c43635c12ce504bf8d0fcffe128e45c5e7f3d7e225387f96b43ce  usr/lib/x86-mes/libc+tcc.s
	\\b88bf572e56377bf5c7a4f9a82bc81cfad574bcc9235bcf843318c9c2225ad7d  usr/lib/x86-mes/libc.s
	\\58c2111bb5997d592de58595f6d60e3bfb326fc7edf9811b49f50f837db35293  usr/lib/x86-mes/libmescc.a
	\\26e1255401eb8313d6cb38eed52d73ebd4429573f1d151d62f15d6b4cdd50145  usr/lib/x86-mes/libc+tcc.a
	\\cd4469a62040ad19cfc06ad664da9119b271402d215405758a816438ab0a5216  usr/lib/x86-mes/libc.a
	\\82cac4353375a52efecc6fda1f8b37373988fe41ed197b63d8e906321b105d77  usr/lib/linux/x86-mes/elf32-header.hex2
	\\f9873d9aab12e70f24d97f8319e17a1e698ca60779ae9a6ab3ede648cd60fc61  usr/lib/linux/x86-mes/elf32-footer-single-main.hex2
	\\

## What live-bootstrap installs and hashes, under `prefix`.
installed : Str -> List(Build.Input)
installed = |prefix| [
	Build.artifact({ producer: "//mes:mes-m2" }, "mes-m2", "${prefix}/bin/mes-m2"),
	Build.artifact({ producer: "//mes:mescc.scm" }, "mescc.scm", "${prefix}/bin/mescc.scm"),
	Mes.file("lib/x86-mes/x86.M1", "${prefix}/lib/x86-mes/x86.M1"),
	Mes.file("lib/linux/x86-mes/elf32-header.hex2", "${prefix}/lib/linux/x86-mes/elf32-header.hex2"),
	Mes.file("lib/linux/x86-mes/elf32-footer-single-main.hex2", "${prefix}/lib/linux/x86-mes/elf32-footer-single-main.hex2"),
].concat(built_libraries("${prefix}/lib/x86-mes"))

## The libraries and their assembly, in `directory`.
built_libraries : Str -> List(Build.Input)
built_libraries = |directory| [
	object("crt1", "crt1.o", "${directory}/crt1.o"),
	object("crt1", "crt1.s", "${directory}/crt1.s"),
	object("libmescc", "libmescc.o", "${directory}/libmescc.a"),
	object("libmescc", "libmescc.s", "${directory}/libmescc.s"),
].concat(["libc.a", "libc.s", "libc+tcc.a", "libc+tcc.s"].map(|name| Build.artifact({ producer: "//mes:${name}" }, name, "${directory}/${name}")))

source : Build(Build.Built)
source = Build.fetch({
	name: "//mes:source",
	group: "source",
	url: "https://mirrors.kernel.org/gnu/mes/mes-0.28.tar.gz",
	digest: Sha256("22d92e0b76d413dacd2eaa6db864093926f111389aa515a447555d4a2ff07842"),
	unpack: TarGz({ strip: 1 }),
})

## The C parser that MesCC uses, in live-bootstrap's archive of it.
nyacc_source : Build(Build.Built)
nyacc_source = Build.fetch({
	name: "//mes:nyacc-source",
	group: "source",
	url: "https://files.bootstrapping.world/nyacc-1.00.2-lb1.tar.gz",
	digest: Sha256("708c943f89c972910e9544ee077771acbd0a2c0fc6d33496fe158264ddb65327"),
	unpack: TarGz({ strip: 1 }),
})

## live-bootstrap supplies `include/mes/config.h`.
config = Build.text("#undef SYSTEM_LIBC\n#define MES_VERSION \"0.28\"\n", "include/mes/config.h")

tool : Str, Str -> Build.Input
tool = |name, path| Stage0.file("x86/bin/${name}", path)

made : Str -> Build.Input
made = |name| Build.artifact({ producer: "//mes:${name}" }, name, name)

step : Str, List(Str), List(Build.Input) -> Build(Build.Built)
step = |name, argv, inputs| Build.task(
	"//mes:${name}",
	"mes",
	Run({ toolchain: Build.no_toolchain, argv: argv.append(Build.output_path(name)), env: [], inputs, outputs: [Build.output(name, name)] }),
)

## The commands of Mes's `kaem.run` for x86. live-bootstrap moves the program
## from its address there, 0x1000000, to the one that the stage0 tools use.
m2_steps : List(Build(Build.Built))
m2_steps = [
	step(
		"mes.M1",
		["./M2-Planet", "--debug", "--architecture", "x86", "-D", "__i386__=1", "-D", "__linux__=1"].concat(m2_sources.map(|path| ["-f", path]).join()).append("-o"),
		[tool("M2-Planet", "M2-Planet")].concat(m2_sources.fold([], |seen, path| if (seen.contains(path)) seen else seen.append(path)).map(|path| if (path == "include/mes/config.h") config else Mes.file(path, path))),
	),
	step("mes.blood-elf-M1", ["./blood-elf", "--little-endian", "--little-endian", "-f", "mes.M1", "-o"], [tool("blood-elf", "blood-elf"), made("mes.M1")]),
	step(
		"mes.hex2",
		["./M1", "--architecture", "x86", "--little-endian"].concat(m1_sources.map(|path| ["-f", path]).join()).concat(["-f", "mes.M1", "-f", "mes.blood-elf-M1", "-o"]),
		[tool("M1", "M1"), made("mes.M1"), made("mes.blood-elf-M1")].concat(m1_sources.map(|path| Mes.file(path, path))),
	),
	step("mes-m2", ["./hex2", "--architecture", "x86", "--little-endian", "--base-address", "0x8048000", "-f", elf_header, "-f", "mes.hex2", "-o"], [tool("hex2", "hex2"), Mes.file(elf_header, elf_header), made("mes.hex2")]),
]

m1_sources = ["lib/m2/x86/x86_defs.M1", "lib/x86-mes/x86.M1", "lib/linux/x86-mes-m2/crt1.M1"]

elf_header = "lib/m2/x86/ELF-x86.hex2"

## What Mes reads as it runs, and how many cells it may use.
env : Str -> List(Build.Env)
env = |arena| [
	{ name: "MES_PREFIX", value: "/tmp/work" },
	{ name: "GUILE_LOAD_PATH", value: "/tmp/work/mes/module:/tmp/work/module:/tmp/work/nyacc/module" },
	{ name: "MES_ARENA", value: arena },
	{ name: "MES_MAX_ARENA", value: arena },
	{ name: "PATH", value: "/tmp/work/bin" },
]

## The interpreter with its modules and nyacc's. Nothing reads the generated
## `psyntax.pp` there, which live-bootstrap deletes.
interpreter : List(Build.Input)
interpreter = [
	Build.artifact({ producer: "//mes:mes-m2" }, "mes-m2", "bin/mes-m2"),
	Mes.file("mes", "mes"),
	Mes.file("module", "module"),
	Build.artifact({ producer: "//mes:nyacc-source" }, "source/module", "nyacc/module"),
]

parser_tables = "nyacc/module/nyacc/lang/c99/mach.d"

## nyacc's archive has the tables of its parsers, which it generated. Mes
## generates them again, in a directory that hides those.
nyacc : Build(Build.Built)
nyacc = Build.task(
	"//mes:nyacc",
	"mes",
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/kaem", "--verbose", "--strict", "--file", "nyacc.kaem"],
		env: env("20000000"),
		inputs: interpreter.concat([
			tool("kaem", "bin/kaem"),
			Build.text(
				\\cd nyacc
				\\../bin/mes-m2 -L module gen-cpp-files.scm
				\\MES_ARENA=32000000
				\\../bin/mes-m2 -L module gen-c99-files.scm
				\\MES_ARENA=20000000
				\\../bin/mes-m2 -L module gen-c99cx-files.scm
				\\
				,
				"nyacc.kaem",
			),
		]).concat(["gen-cpp-files.scm", "gen-c99-files.scm", "gen-c99cx-files.scm"].map(|name| Build.artifact({ producer: "//mes:nyacc-source" }, "source/${name}", "nyacc/${name}"))),
		outputs: [Build.mounted("mach.d", parser_tables)],
	}),
)

## The script that starts MesCC, with what `configure` would fill in.
## live-bootstrap takes the version from a variable that nothing sets, so the
## hash that it publishes is of a script without one.
mescc_scm : Build(Build.Built)
mescc_scm = Build.task(
	"//mes:mescc.scm",
	"mes",
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/kaem", "--verbose", "--strict", "--file", "mescc.kaem"],
		env: [{ name: "PATH", value: "/tmp/work/bin" }],
		inputs: [
			tool("kaem", "bin/kaem"),
			tool("replace", "bin/replace"),
			Mes.file("scripts/mescc.scm.in", "mescc.scm.in"),
			Build.text(
				\\replace --file mescc.scm.in --output /tmp/out/mescc.scm --match-on @prefix@ --replace-with /usr
				\\replace --file /tmp/out/mescc.scm --output /tmp/out/mescc.scm --match-on @VERSION@ --replace-with \${MES_VERSION}
				\\replace --file /tmp/out/mescc.scm --output /tmp/out/mescc.scm --match-on @mes_cpu@ --replace-with x86
				\\replace --file /tmp/out/mescc.scm --output /tmp/out/mescc.scm --match-on @mes_kernel@ --replace-with linux
				\\
				,
				"mescc.kaem",
			),
		],
		outputs: [Build.output("mescc.scm", "mescc.scm")],
	}),
)

## MesCC: Mes with its compiler's script, the tools that it starts, and Mes's
## headers and libraries. live-bootstrap copies the headers of the CPU to
## `include/arch`.
compiler : List(Build.Input)
compiler = interpreter.concat([
	Build.overlay({ producer: "//mes:nyacc" }, "mach.d", parser_tables),
	Build.artifact({ producer: "//mes:mescc.scm" }, "mescc.scm", "bin/mescc.scm"),
	tool("M1", "bin/M1"),
	tool("hex2", "bin/hex2"),
	tool("blood-elf", "bin/blood-elf"),
	Mes.file("include", "include"),
	Mes.file("lib", "lib"),
]).concat(["kernel-stat.h", "signal.h", "syscall.h"].map(|name| Mes.file("include/linux/x86/${name}", "include/arch/${name}")))

object : Str, Str, Str -> Build.Input
object = |name, output, path| Build.artifact({ producer: "//mes:compile/${name}" }, "build/${output}", path)

## Compiles a C file to `NAME.s`, and assembles that to `NAME.o`.
compile : Str, Str, List(Build.Input) -> Build(Build.Built)
compile = |name, path, inputs| Mes.mescc(
	["-D", "HAVE_CONFIG_H=1", "-I", "../include", "-I", "../include/linux/x86", "-c", "../${path}"],
	{ name: "//mes:compile/${name}", group: "mes", arena: "20000000", inputs: inputs.append(config) },
)

## Joins files with `catm`, which is how a library gets its parts: the C files
## that it compiles as one, and the objects and assembly of an archive.
join : Str, List(Build.Input), List(Str) -> Build(Build.Built)
join = |name, inputs, paths| Build.task(
	"//mes:${name}",
	"mes",
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/catm", Build.output_path(name)].concat(paths),
		env: [],
		inputs: [tool("catm", "bin/catm")].concat(inputs),
		outputs: [Build.output(name, name)],
	}),
)

objects : List(Build(Build.Built))
objects = [compile("crt1", "lib/linux/x86-mes-mescc/crt1.c", [])].concat(
	sources.map(
		|(name, paths)| [
			join("${name}.c", [Mes.file("lib", "lib")], paths),
			compile(name, "${name}.c", [made("${name}.c")]),
		],
	).join(),
)

## An archive of Mes is its objects, one after the other.
archives : List(Build(Build.Built))
archives = [".a", ".s"].map(
	|kind| {
		part = |name| object(name, if (kind == ".a") "${name}.o" else "${name}.s", "${name}${kind}")
		[
			join("libc${kind}", [part("libc-mini"), part("libc")], ["libc-mini${kind}", "libc${kind}"]),
			join("libc+tcc${kind}", [part("libc-mini"), part("libc"), part("libc+tcc")], ["libc-mini${kind}", "libc${kind}", "libc+tcc${kind}"]),
		]
	},
).join()

## The C files of each library, from live-bootstrap's script.
sources : List((Str, List(Str)))
sources = [
	(
		"libc-mini",
		[
			"lib/mes/__init_io.c",
			"lib/mes/eputs.c",
			"lib/mes/oputs.c",
			"lib/mes/globals.c",
			"lib/stdlib/exit.c",
			"lib/linux/x86-mes-mescc/_exit.c",
			"lib/linux/x86-mes-mescc/_write.c",
			"lib/stdlib/puts.c",
			"lib/string/strlen.c",
		],
	),
	(
		"libmescc",
		[
			"lib/mes/globals.c",
			"lib/linux/x86-mes-mescc/syscall-internal.c",
		],
	),
	(
		"libc",
		[
			"lib/ctype/isnumber.c",
			"lib/mes/abtol.c",
			"lib/mes/cast.c",
			"lib/mes/eputc.c",
			"lib/mes/fdgetc.c",
			"lib/mes/fdputc.c",
			"lib/mes/fdputs.c",
			"lib/mes/fdungetc.c",
			"lib/mes/itoa.c",
			"lib/mes/ltoa.c",
			"lib/mes/ltoab.c",
			"lib/mes/mes_open.c",
			"lib/mes/ntoab.c",
			"lib/mes/oputc.c",
			"lib/mes/ultoa.c",
			"lib/mes/utoa.c",
			"lib/ctype/isdigit.c",
			"lib/ctype/isspace.c",
			"lib/ctype/isxdigit.c",
			"lib/mes/assert_msg.c",
			"lib/posix/write.c",
			"lib/stdlib/atoi.c",
			"lib/linux/lseek.c",
			"lib/mes/__assert_fail.c",
			"lib/mes/__buffered_read.c",
			"lib/mes/__mes_debug.c",
			"lib/posix/execv.c",
			"lib/posix/getcwd.c",
			"lib/posix/getenv.c",
			"lib/posix/isatty.c",
			"lib/posix/open.c",
			"lib/posix/buffered-read.c",
			"lib/posix/setenv.c",
			"lib/posix/wait.c",
			"lib/dirent/closedir.c",
			"lib/dirent/opendir.c",
			"lib/stdio/fgetc.c",
			"lib/stdio/fputc.c",
			"lib/stdio/fputs.c",
			"lib/stdio/getc.c",
			"lib/stdio/getchar.c",
			"lib/stdio/putc.c",
			"lib/stdio/putchar.c",
			"lib/stdio/ungetc.c",
			"lib/stdlib/calloc.c",
			"lib/stdlib/free.c",
			"lib/stdlib/realloc.c",
			"lib/string/memchr.c",
			"lib/string/memcmp.c",
			"lib/string/memcpy.c",
			"lib/string/memmove.c",
			"lib/string/memset.c",
			"lib/string/strcmp.c",
			"lib/string/strcpy.c",
			"lib/string/strncmp.c",
			"lib/posix/raise.c",
			"lib/linux/access.c",
			"lib/linux/brk.c",
			"lib/linux/chdir.c",
			"lib/linux/chmod.c",
			"lib/linux/clock_gettime.c",
			"lib/linux/dup.c",
			"lib/linux/dup2.c",
			"lib/linux/execve.c",
			"lib/linux/fork.c",
			"lib/linux/fsync.c",
			"lib/linux/_getcwd.c",
			"lib/linux/gettimeofday.c",
			"lib/linux/ioctl3.c",
			"lib/linux/malloc.c",
			"lib/linux/_open3.c",
			"lib/linux/_read.c",
			"lib/linux/readdir.c",
			"lib/linux/rename.c",
			"lib/linux/time.c",
			"lib/linux/umask.c",
			"lib/linux/uname.c",
			"lib/linux/unlink.c",
			"lib/linux/utimensat.c",
			"lib/linux/wait4.c",
			"lib/linux/waitpid.c",
			"lib/linux/x86-mes-mescc/syscall.c",
			"lib/linux/getpid.c",
			"lib/linux/kill.c",
			"lib/linux/pipe.c",
			"lib/linux/stat.c",
			"lib/linux/lstat.c",
			"lib/linux/mkdir.c",
			"lib/linux/rmdir.c",
			"lib/linux/link.c",
			"lib/linux/symlink.c",
			"lib/linux/close.c",
			"lib/linux/nanosleep.c",
			"lib/linux/fcntl.c",
			"lib/linux/fstat.c",
			"lib/linux/getdents.c",
		],
	),
	(
		"libc+tcc",
		[
			"lib/ctype/islower.c",
			"lib/ctype/isupper.c",
			"lib/ctype/tolower.c",
			"lib/ctype/toupper.c",
			"lib/mes/abtod.c",
			"lib/mes/dtoab.c",
			"lib/mes/search-path.c",
			"lib/posix/execvp.c",
			"lib/stdio/fclose.c",
			"lib/stdio/fdopen.c",
			"lib/stdio/ferror.c",
			"lib/stdio/fflush.c",
			"lib/stdio/fopen.c",
			"lib/stdio/fprintf.c",
			"lib/stdio/fread.c",
			"lib/stdio/fseek.c",
			"lib/stdio/ftell.c",
			"lib/stdio/fwrite.c",
			"lib/stdio/printf.c",
			"lib/stdio/remove.c",
			"lib/stdio/snprintf.c",
			"lib/stdio/sprintf.c",
			"lib/stdio/sscanf.c",
			"lib/stdio/vfprintf.c",
			"lib/stdio/vprintf.c",
			"lib/stdio/vsnprintf.c",
			"lib/stdio/vsprintf.c",
			"lib/stdio/vsscanf.c",
			"lib/stdlib/abort.c",
			"lib/stdlib/qsort.c",
			"lib/stdlib/strtod.c",
			"lib/stdlib/strtof.c",
			"lib/stdlib/strtol.c",
			"lib/stdlib/strtold.c",
			"lib/stdlib/strtoll.c",
			"lib/stdlib/strtoul.c",
			"lib/stdlib/strtoull.c",
			"lib/string/memmem.c",
			"lib/string/strcat.c",
			"lib/string/strchr.c",
			"lib/string/strlwr.c",
			"lib/string/strncpy.c",
			"lib/string/strrchr.c",
			"lib/string/strstr.c",
			"lib/string/strupr.c",
			"lib/stub/sigaction.c",
			"lib/stub/ldexp.c",
			"lib/stub/mprotect.c",
			"lib/stub/localtime.c",
			"lib/stub/sigemptyset.c",
			"lib/x86-mes-mescc/setjmp.c",
			"lib/linux/close.c",
			"lib/linux/rmdir.c",
			"lib/linux/stat.c",
		],
	),
]

## The files that `kaem.run` gives M2-Planet, in its order. One is there twice.
m2_sources : List(Str)
m2_sources = [
	"include/mes/config.h",
	"include/mes/lib-mini.h",
	"include/mes/lib.h",
	"lib/linux/x86-mes-m2/crt1.c",
	"lib/mes/__init_io.c",
	"lib/linux/x86-mes-m2/_exit.c",
	"lib/linux/x86-mes-m2/_write.c",
	"lib/mes/globals.c",
	"lib/m2/cast.c",
	"lib/stdlib/exit.c",
	"lib/mes/write.c",
	"include/linux/x86/syscall.h",
	"lib/linux/x86-mes-m2/syscall.c",
	"lib/stub/__raise.c",
	"lib/linux/brk.c",
	"lib/linux/malloc.c",
	"lib/string/memset.c",
	"lib/linux/read.c",
	"lib/mes/fdgetc.c",
	"lib/stdio/getchar.c",
	"lib/stdio/putchar.c",
	"lib/stub/__buffered_read.c",
	"include/errno.h",
	"include/fcntl.h",
	"lib/linux/_open3.c",
	"lib/linux/open.c",
	"lib/mes/mes_open.c",
	"lib/string/strlen.c",
	"lib/mes/eputs.c",
	"lib/mes/fdputc.c",
	"lib/mes/eputc.c",
	"include/time.h",
	"include/sys/time.h",
	"include/m2/types.h",
	"include/sys/types.h",
	"include/sys/utsname.h",
	"include/mes/constants.h",
	"include/mes/mes.h",
	"include/mes/builtins.h",
	"include/mes/symbols.h",
	"lib/mes/__assert_fail.c",
	"lib/mes/assert_msg.c",
	"lib/mes/fdputc.c",
	"lib/string/strncmp.c",
	"lib/posix/getenv.c",
	"lib/mes/fdputs.c",
	"lib/mes/ntoab.c",
	"lib/ctype/isdigit.c",
	"lib/ctype/isxdigit.c",
	"lib/ctype/isspace.c",
	"lib/ctype/isnumber.c",
	"lib/mes/abtol.c",
	"lib/stdlib/atoi.c",
	"lib/string/memcpy.c",
	"lib/stdlib/free.c",
	"lib/stdlib/realloc.c",
	"lib/string/strcpy.c",
	"lib/mes/itoa.c",
	"lib/mes/ltoa.c",
	"lib/mes/fdungetc.c",
	"lib/posix/setenv.c",
	"lib/linux/access.c",
	"include/linux/m2/kernel-stat.h",
	"include/sys/stat.h",
	"lib/linux/chmod.c",
	"lib/linux/ioctl3.c",
	"include/sys/ioctl.h",
	"lib/m2/isatty.c",
	"include/signal.h",
	"lib/linux/fork.c",
	"lib/m2/execve.c",
	"lib/m2/execv.c",
	"include/sys/resource.h",
	"lib/linux/wait4.c",
	"lib/linux/waitpid.c",
	"lib/linux/gettimeofday.c",
	"lib/linux/clock_gettime.c",
	"lib/m2/time.c",
	"lib/linux/_getcwd.c",
	"include/limits.h",
	"lib/m2/getcwd.c",
	"lib/linux/dup.c",
	"lib/linux/dup2.c",
	"lib/string/strcmp.c",
	"lib/string/memcmp.c",
	"lib/linux/uname.c",
	"lib/linux/unlink.c",
	"src/builtins.c",
	"src/core.c",
	"src/display.c",
	"src/eval-apply.c",
	"src/gc.c",
	"src/hash.c",
	"src/lib.c",
	"src/math.c",
	"src/mes.c",
	"src/module.c",
	"src/posix.c",
	"src/reader.c",
	"src/string.c",
	"src/struct.c",
	"src/symbol.c",
	"src/variable.c",
	"src/compiler.c",
	"src/vector.c",
]
