import Stage0
import Tcc
import pf.Build

## Builds GNU Make 3.82 with TinyCC, by live-bootstrap's
## `steps/make-3.82/pass1.kaem`. Each C file is an action, and one more links
## them.
Make := [].{
	builds : List(Build(Build.Built))
	builds = [archive, unpacked, Make.program, Make.checked].concat(sources.map(compile))

	program : Build(Build.Built)
	program = Tcc.cc({
		name: "//make:make",
		group: "make",
		directory,
		arguments: ["-static", "-o", Build.output_path("make")].concat(sources.map(|(_, path)| object(path))),
		inputs: sources.map(|(_, path)| Build.artifact({ producer: "//make:${object(path)}" }, object(path), "${directory}/${object(path)}")),
		output: "make",
	})

	## Compares `make` with live-bootstrap's hash, and runs it.
	checked : Build(Build.Built)
	checked = Build.task(
		"//make:checksums",
		"make",
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/bin/kaem", "--verbose", "--strict", "--file", "check.kaem"],
			env: [{ name: "PATH", value: "/bin:/usr/bin" }],
			inputs: [
				Stage0.file("x86/bin/kaem", "bin/kaem"),
				Stage0.file("x86/bin/sha256sum", "bin/sha256sum"),
				Build.artifact({ producer: "//make:make" }, "make", "usr/bin/make"),
				Build.text("28d4a9922590a7850cd0ae96e6cdb5dfb0e7f2952ec11011a41e873bb99b69c0  /usr/bin/make\n", "checksums"),
				Build.text("sha256sum -c checksums\nmake --version\n", "check.kaem"),
			],
			output: "checked",
		}),
	)
}

## Where live-bootstrap unpacks Make.
directory = "steps/make-3.82/build/make-3.82"

archive : Build(Build.Built)
archive = Build.fetch({
	name: "//make:archive",
	group: "source",
	url: "https://mirrors.kernel.org/gnu/make/make-3.82.tar.bz2",
	digest: Sha256("e2c1a73f179c40c71e2fe8abf8a8a0688b8499538512984da4a76958d0402966"),
	unpack: File,
})

unpacked : Build(Build.Built)
unpacked = Stage0.unpack({ name: "//make:source", group: "make", archive: { producer: "//make:archive" } })

## `fnmatch.o` for `glob/fnmatch.c`.
object : Str -> Str
object = |path| "${(path.split_on("/").last() ?? path).drop_suffix(".c")}.o"

## Make's sources, with an empty `config.h` in place of the one that
## `configure` would write.
compile : (List(Str), Str) -> Build(Build.Built)
compile = |(flags, path)| Tcc.cc({
	name: "//make:${object(path)}",
	group: "make",
	directory,
	arguments: ["-c"].concat(flags).concat(["-o", Build.output_path(object(path)), path]),
	inputs: [Build.artifact({ producer: "//make:source" }, "source/make-3.82", directory), Build.text("", "${directory}/config.h")],
	output: object(path),
})

## The C files of `pass1.kaem`, each with its flags.
sources : List((List(Str), Str))
sources = [
	([], "getopt.c"),
	([], "getopt1.c"),
	(["-I.", "-Iglob", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DHAVE_STDINT_H"], "ar.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DHAVE_FCNTL_H"], "arscan.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DFILE_TIMESTAMP_HI_RES=0"], "commands.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DSCCS_GET=\"/nullop\""], "default.c"),
	(["-I.", "-Iglob", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DHAVE_DIRENT_H"], "dir.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "expand.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DFILE_TIMESTAMP_HI_RES=0"], "file.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-Dvfork=fork"], "function.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "implicit.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DHAVE_DUP2", "-DHAVE_STRCHR", "-Dvfork=fork"], "job.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DLOCALEDIR=\"/fake-locale\"", "-DPACKAGE=\"fake-make\"", "-DHAVE_MKTEMP", "-DHAVE_GETCWD"], "main.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DHAVE_STRERROR", "-DHAVE_VPRINTF", "-DHAVE_ANSI_COMPILER", "-DHAVE_STDARG_H"], "misc.c"),
	(["-I.", "-Iglob", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DINCLUDEDIR=\"/usr/include\""], "read.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART", "-DFILE_TIMESTAMP_HI_RES=0", "-DHAVE_FCNTL_H", "-DLIBDIR=\"/usr/lib\""], "remake.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "rule.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "signame.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "strcache.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "variable.c"),
	(["-I.", "-DVERSION=\"3.82\""], "version.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "vpath.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "hash.c"),
	(["-I.", "-DHAVE_INTTYPES_H", "-DHAVE_SA_RESTART"], "remote-stub.c"),
	(["-DHAVE_FCNTL_H"], "getloadavg.c"),
	(["-Iglob", "-DSTDC_HEADERS"], "glob/fnmatch.c"),
	(["-Iglob", "-DHAVE_STRDUP", "-DHAVE_DIRENT_H"], "glob/glob.c"),
]
