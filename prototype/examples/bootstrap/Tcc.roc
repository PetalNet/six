import Mes
import Stage0
import pf.Build

## Builds [TinyCC](https://bellard.org/tcc/) by the steps of live-bootstrap's
## `steps/tcc-0.9.26/pass1.kaem` and `steps/tcc-0.9.27/pass1.kaem`.
##
## The first sources are a fork of TinyCC 0.9.26 that MesCC can compile. That
## makes `tcc-mes`, which compiles Mes's C library and then TinyCC again, as
## `tcc-boot0`. Two more rounds make `tcc-boot1` and `tcc-boot2`, which is the
## `tcc` that live-bootstrap installs. It compiles the TinyCC 0.9.27 that
## TinyCC's own project released.
##
## Every TinyCC here looks for its headers and libraries in `/usr`, and records
## the directory that it compiles in. So its actions have their inputs as the
## root, at the paths that live-bootstrap uses.
Tcc := [].{
	builds : List(Build(Build.Built))
	builds = [source, step(patcher), simple_patch, old_tcctools, assembly, Tcc.mes, unified_c(old), Tcc.checked]
		.concat(patch_files(old, ["remove-fileopen", "addback-fileopen"]))
		.concat(compilers.map(|compiler| library(old, compiler, old_libtcc1(compiler))).join())
		.concat(compilers.drop_last(1).map_with_index(|compiler, i| next(compiler, "tcc-boot${i.to_str()}")))
		.concat(getopt)
		.concat([archive, unpacked, new_tcctools, new_tccelf, released, unified_c(new), Tcc.hello])
		.concat(patch_files(new, ["remove-fileopen", "addback-fileopen", "fiwix-paddr", "check-reloc-null"]))
		.concat(library(new, release, new_libtcc1))

	## `tcc-mes`, which looks for its headers and libraries in `/usr`, where
	## live-bootstrap installs Mes's.
	mes : Build(Build.Built)
	mes = Mes.mescc(
		["--base-address", "0x08048000", "-o", "tcc-mes", "../tcc.s", "-l", "c+tcc"],
		{ name: "//tcc:tcc-mes", group: "tcc", arena, inputs: Mes.libraries.concat([empty_config, Build.artifact({ producer: "//tcc:tcc.s" }, "build/tcc.s", "tcc.s")]) },
	)

	## Compares what the steps made with live-bootstrap's hashes, and runs the
	## last compiler.
	checked : Build(Build.Built)
	checked = Build.task(
		"//tcc:checksums",
		"tcc",
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/bin/kaem", "--verbose", "--strict", "--file", "check.kaem"],
			env: [{ name: "PATH", value: "/bin" }],
			inputs: [
				tool("kaem"),
				tool("sha256sum"),
				Build.artifact({ producer: "//tcc:simple-patch" }, "simple-patch", "usr/bin/simple-patch"),
				binary("tcc-mes"),
				binary("tcc-boot0"),
				binary("tcc-boot1"),
				Build.artifact({ producer: "//tcc:tcc-boot2" }, "tcc-boot2", "usr/bin/tcc"),
				made(last, "libgetopt.a", "${libdir}/libgetopt.a"),
				Build.text(checksums, "checksums"),
				Build.text("sha256sum -c checksums\n/usr/bin/tcc -version\n", "check.kaem"),
			].concat(installed(last)),
			output: "checked",
		}),
	)

	## Runs TinyCC 0.9.27 in `directory` of the inputs, to write `output`. The
	## inputs are the root, with the compiler at `/usr/bin/tcc`, and Mes's
	## headers and C library where it looks for them.
	cc : { name : Str, group : Str, directory : Str, arguments : List(Str), inputs : List(Build.Input), output : Str } -> Build(Build.Built)
	cc = |{ name, group, directory, arguments, inputs, output }| Build.task(
		name,
		group,
		RunIn({
			directory,
			stdout: "log",
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/tcc"].concat(arguments),
			env: [],
			inputs: Tcc.installation.concat(inputs),
			outputs: [Build.output(output, output)],
		}),
	)

	## TinyCC 0.9.27 at `usr/bin/tcc`, with Mes's headers and the library that
	## it compiled.
	installation : List(Build.Input)
	installation = [Build.artifact({ producer: "//tcc:${release}" }, release, "usr/bin/tcc")].concat(headers).concat(installed(release))

	## Compares TinyCC 0.9.27 with live-bootstrap's hash, and has it compile a
	## program with the library that it compiled, which then runs.
	hello : Build(Build.Built)
	hello = Build.task(
		"//tcc:hello",
		new.group,
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/bin/kaem", "--verbose", "--strict", "--file", "hello.kaem"],
			env: [{ name: "PATH", value: "/bin:/usr/bin" }],
			inputs: [
				tool("kaem"),
				tool("sha256sum"),
				Build.text("${release_sha256}  /usr/bin/tcc\n", "checksums"),
				Build.text("#include <stdio.h>\n\nint\nmain (int argc, char **argv)\n{\n  printf (\"Hello from a C compiler that %d bytes led to.\\n\", 181);\n  return 0;\n}\n", "hello.c"),
				Build.text("sha256sum -c checksums\ntcc -version\ntcc -static -o /tmp/hello hello.c\n/tmp/hello\n", "hello.kaem"),
			].concat(Tcc.installation),
			output: "hello",
		}),
	)
}

## `/usr/bin/tcc` in live-bootstrap's `tcc-0.9.27.checksums`.
release_sha256 = "4d6493a4ad426f1051f13b918c8c22db2a73a27dc49b0fe1964ad7e919e5fb4c"

## `simple-patch-1.0.x86.checksums` and `tcc-0.9.26.x86.checksums` of
## live-bootstrap.
checksums =
	\\887c9270655ceb8a07b7b244d893ba9d0377d66bacd85b4cf9ceb28e5884000f  /usr/bin/simple-patch
	\\2b15c85f1a3be3772e158e4c9aa4a8fd8daae098ed0fc39a4649a2d76bf7b5a2  /usr/bin/tcc-mes
	\\ea464b2f1a3a3132dab9b1bc5c5b2c659e0af5aae554bbaabcf7903c00709f8b  /usr/bin/tcc-boot0
	\\d9116def97648ea915ec1a031d52699b6ab0a40eebd324eaa31689c85aefcfbb  /usr/bin/tcc-boot1
	\\b9dce87d3fb63d23de450b4a8762d937685a874bb36fa1b033f4ca99c6fbd008  /usr/bin/tcc
	\\a6172e528e296086517dde85ec44dbec00cccedf391fe78859be6ed7c23eb6bb  /usr/lib/mes/libc.a
	\\12c07ae103e7e3b390150a79e5c600d88de14e9bb73a066f6342582729ef5a3f  /usr/lib/mes/libgetopt.a
	\\76d280e0733f2c84aad180968167d789a825ac56526bddba4f100d6d74851027  /usr/lib/mes/crt1.o
	\\09d4f9821a2566f7e56381a19259c41bd97f3c5ed83f490705acbfd1139a7736  /usr/lib/mes/crti.o
	\\461ca1494737fab86fe1c1d3addeaf9d0ece413e353abcdea8674db3f700cda3  /usr/lib/mes/crtn.o
	\\136f97c356445ef95c35ae1b6fb2f7a0546e3cf47b45cb4ee79d0a8f29cd04b4  /usr/lib/mes/tcc/libtcc1.a
	\\

arena = "30000000"

tool : Str -> Build.Input
tool = |name| Stage0.file("x86/bin/${name}", "bin/${name}")

## Mes's own steps define `HAVE_CONFIG_H`, and these do not.
empty_config = Build.text("", "include/mes/config.h")

source : Build(Build.Built)
source = Build.fetch({
	name: "//tcc:source",
	group: "source",
	url: "https://lilypond.org/janneke/tcc/tcc-0.9.26-1147-gee75a10c.tar.gz",
	digest: Sha256("6b8cbd0a5fed0636d4f0f763a603247bc1935e206e1cc5bda6a2818bab6e819f"),
	unpack: TarGz({ strip: 1 }),
})

## A file of live-bootstrap's steps. Its archive has links to directories,
## which Six does not unpack.
step : Str -> Build(Build.Built)
step = |path| Build.fetch({
	name: "//tcc:live-bootstrap/${path}",
	group: "source",
	url: "https://raw.githubusercontent.com/fosslinux/live-bootstrap/390b0f2633f1fbcf0da8120fae580df6ab81e178/steps/${path}",
	digest: Locked,
	unpack: File,
})

stepped : Str, Str -> Build.Input
stepped = |name, path| Build.artifact({ producer: "//tcc:live-bootstrap/${name}" }, "source", path)

patcher = "simple-patch-1.0/src/simple-patch.c"

simple_patch : Build(Build.Built)
simple_patch = Stage0.compile({ name: "//tcc:simple-patch", group: "tcc", file: "src/simple-patch.c", inputs: [stepped(patcher, "src/simple-patch.c")], output: "simple-patch" })

## The patches named `pairs` in a version's `simple-patches`, each as the text
## before and after.
patch_files : Version, List(Str) -> List(Build(Build.Built))
patch_files = |{ pkg, .. }, pairs| pairs.map(|pair| [".before", ".after"].map(|side| step("${pkg}/simple-patches/${pair}${side}"))).join()

## Applies patches to a file of TinyCC's sources.
patch : Version, { file : Str, original : Build.Input, pairs : List(Str) } -> Build(Build.Built)
patch = |{ pkg, group, .. }, { file: name, original, pairs }| Build.task(
	"//tcc:${pkg}/${name}",
	group,
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/kaem", "--verbose", "--strict", "--file", "patch.kaem"],
		env: [{ name: "PATH", value: "/tmp/work/bin" }],
		inputs: [
			tool("kaem"),
			tool("cp"),
			Build.artifact({ producer: "//tcc:simple-patch" }, "simple-patch", "bin/simple-patch"),
			original,
			Build.text(Str.join_with(["cp ${name} /tmp/out/${name}\n"].concat(pairs.map(|pair| "simple-patch /tmp/out/${name} patches/${pair}.before patches/${pair}.after\n")), ""), "patch.kaem"),
		].concat(pairs.map(|pair| [".before", ".after"].map(|side| stepped("${pkg}/simple-patches/${pair}${side}", "patches/${pair}${side}"))).join()),
		outputs: [Build.output(name, name)],
	}),
)

patched : Version, Str, Str -> Build.Input
patched = |{ pkg, .. }, name, path| Build.artifact({ producer: "//tcc:${pkg}/${name}" }, name, path)

## `tcc -ar` opened the archive that it writes before it had read its
## arguments. The patches move that.
old_tcctools : Build(Build.Built)
old_tcctools = patch(old, { file: "tcctools.c", original: Build.artifact({ producer: "//tcc:source" }, "source/tcctools.c", "tcctools.c"), pairs: ["remove-fileopen", "addback-fileopen"] })

## MesCC compiles all of TinyCC as one file, with the paths that `tcc-mes` will
## search.
assembly : Build(Build.Built)
assembly = Mes.mescc(
	["-S", "-o", "tcc.s", "-I", Build.input_path("include"), "-I", "../tcc"].concat(defines.map(|define| ["-D", define]).join()).append("../tcc/tcc.c"),
	{
		name: "//tcc:tcc.s",
		group: "tcc",
		arena,
		inputs: [
			empty_config,
			Build.artifact({ producer: "//tcc:source" }, "source", "tcc"),
			Build.overlay({ producer: "//tcc:${old.pkg}/tcctools.c" }, "tcctools.c", "tcc/tcctools.c"),
			Build.text("", "tcc/config.h"),
		],
	},
)

defines : List(Str)
defines = [
	"BOOTSTRAP=1",
	"HAVE_LONG_LONG=0",
	"TCC_TARGET_I386=1",
	"inline=",
	"CONFIG_TCCDIR=\"/usr/lib/mes/tcc\"",
	"CONFIG_SYSROOT=\"/\"",
	"CONFIG_TCC_CRTPREFIX=\"/usr/lib/mes\"",
	"CONFIG_TCC_ELFINTERP=\"/mes/loader\"",
	"CONFIG_TCC_SYSINCLUDEPATHS=\"/usr/include/mes\"",
	"TCC_LIBGCC=\"/usr/lib/mes/libc.a\"",
	"CONFIG_TCC_LIBTCC1_MES=0",
	"CONFIG_TCCBOOT=1",
	"CONFIG_TCC_STATIC=1",
	"CONFIG_USE_LIBGCC=1",
	"TCC_VERSION=\"0.9.26\"",
	"ONE_SOURCE=1",
]

## A step of live-bootstrap: its name, the group of its tasks here, and where
## it unpacks TinyCC and Mes.
Version : { pkg : Str, group : Str, tcc_dir : Str, mes_dir : Str }

old : Version
old = { pkg: "tcc-0.9.26", group: "tcc", tcc_dir: "steps/tcc-0.9.26/build/tcc-0.9.26-1147-gee75a10c", mes_dir: "steps/tcc-0.9.26/build/mes-0.28" }

new : Version
new = { pkg: "tcc-0.9.27", group: "tcc-0.9.27", tcc_dir: "steps/tcc-0.9.27/build/tcc-0.9.27", mes_dir: "steps/tcc-0.9.27/build/mes-0.28" }

## The compilers of 0.9.26, each built by the one before it.
compilers = ["tcc-mes", "tcc-boot0", "tcc-boot1", "tcc-boot2"]

last = "tcc-boot2"

## TinyCC 0.9.27, as the last of those compiles it.
release = "tcc-0.9.27"

## Where live-bootstrap installs Mes's library.
libdir = "usr/lib/mes"

binary : Str -> Build.Input
binary = |compiler| Build.artifact({ producer: "//tcc:${compiler}" }, if (compiler == "tcc-mes") "build/tcc-mes" else compiler, "usr/bin/${compiler}")

made : Str, Str, Str -> Build.Input
made = |compiler, name, path| Build.artifact({ producer: "//tcc:${compiler}/${name}" }, name, path)

## Runs a compiler in `directory`, to write `output`.
run : { name : Str, group : Str, compiler : Str, directory : Str, arguments : List(Str), inputs : List(Build.Input), output : Str } -> Build(Build.Built)
run = |{ name, group, compiler, directory, arguments, inputs, output }| Build.task(
	"//tcc:${name}",
	group,
	RunIn({
		directory,
		stdout: "log",
		toolchain: Build.inputs_as_root,
		argv: ["/usr/bin/${compiler}"].concat(arguments),
		env: [],
		inputs: [binary(compiler)].concat(inputs),
		outputs: [Build.output(output, output)],
	}),
)

## Mes's headers as live-bootstrap installs them, with an empty `config.h`.
headers : List(Build.Input)
headers = [Mes.file("include", "usr/include/mes"), Build.text("", "usr/include/mes/mes/config.h")].concat(
	["kernel-stat.h", "signal.h", "syscall.h"].map(|name| Mes.file("include/linux/x86/${name}", "usr/include/mes/arch/${name}")),
)

## Mes's sources, to compile its library from.
mes_sources : Version -> List(Build.Input)
mes_sources = |{ mes_dir, .. }| headers.concat([Mes.file("include", "${mes_dir}/include"), Mes.file("lib", "${mes_dir}/lib"), Build.text("", "${mes_dir}/include/mes/config.h")])

## The library's C files as one, which each compiler compiles. The later step
## leaves one out.
unified_c : Version -> Build(Build.Built)
unified_c = |{ pkg, group, .. }| Build.task(
	"//tcc:${pkg}/unified-libc.c",
	group,
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/catm", Build.output_path("unified-libc.c")].concat(if (pkg == old.pkg) unified else unified.drop_if(|path| path == "lib/linux/wait4.c")),
		env: [],
		inputs: [tool("catm"), Mes.file("lib", "lib")],
		outputs: [Build.output("unified-libc.c", "unified-libc.c")],
	}),
)

## Compiles a C file of Mes's sources.
object : Version, Str, { name : Str, defines : List(Str), path : Str, inputs : List(Build.Input) } -> Build(Build.Built)
object = |version, compiler, { name, defines: extra, path, inputs }| run({
	name: "${compiler}/${name}",
	group: version.group,
	compiler,
	directory: version.mes_dir,
	arguments: ["-c", "-D", "HAVE_CONFIG_H=1"].concat(extra).concat(["-I", "include", "-I", "include/linux/x86", "-o", Build.output_path(name), path]),
	inputs: mes_sources(version).concat(inputs),
	output: name,
})

## Mes's C library, and TinyCC's own from `libtcc1`, as `compiler` compiles them.
library : Version, Str, Build(Build.Built) -> List(Build(Build.Built))
library = |version, compiler, libtcc1| {
	archived = |name, member| run({
		name: "${compiler}/${name}",
		group: version.group,
		compiler,
		directory: version.mes_dir,
		arguments: ["-ar", "cr", Build.output_path(name), member],
		inputs: [made(compiler, member, "${version.mes_dir}/${member}")],
		output: name,
	})
	[
		object(version, compiler, { name: "crt1.o", defines: [], path: "lib/linux/x86-mes-gcc/crt1.c", inputs: [] }),
		object(version, compiler, { name: "crtn.o", defines: [], path: "lib/linux/x86-mes-gcc/crtn.c", inputs: [] }),
		object(version, compiler, { name: "crti.o", defines: [], path: "lib/linux/x86-mes-gcc/crti.c", inputs: [] }),
		object(version, compiler, { name: "unified-libc.o", defines: [], path: "unified-libc.c", inputs: [Build.artifact({ producer: "//tcc:${version.pkg}/unified-libc.c" }, "unified-libc.c", "${version.mes_dir}/unified-libc.c")] }),
		archived("libc.a", "unified-libc.o"),
		libtcc1,
		archived("libtcc1.a", "libtcc1.o"),
	]
}

## The fork's `libtcc1` is the one in Mes.
old_libtcc1 : Str -> Build(Build.Built)
old_libtcc1 = |compiler| object(old, compiler, { name: "libtcc1.o", defines: ["-D", "HAVE_LONG_LONG=1", "-D", "HAVE_FLOAT=1"], path: "lib/libtcc1.c", inputs: [] })

## What `compiler` made, where the next one links it.
installed : Str -> List(Build.Input)
installed = |compiler| [
	made(compiler, "crt1.o", "${libdir}/crt1.o"),
	made(compiler, "crti.o", "${libdir}/crti.o"),
	made(compiler, "crtn.o", "${libdir}/crtn.o"),
	made(compiler, "libc.a", "${libdir}/libc.a"),
	made(compiler, "libtcc1.a", "${libdir}/tcc/libtcc1.a"),
]

## The fork's sources, with the patched file and an empty `config.h`.
old_sources : List(Build.Input)
old_sources = [
	Build.artifact({ producer: "//tcc:source" }, "source", old.tcc_dir),
	Build.overlay({ producer: "//tcc:${old.pkg}/tcctools.c" }, "tcctools.c", "${old.tcc_dir}/tcctools.c"),
	Build.text("", "${old.tcc_dir}/config.h"),
]

## What every TinyCC here is told about `/usr`.
paths : List(Str)
paths = [
	"TCC_TARGET_I386=1",
	"CONFIG_TCCDIR=\"/usr/lib/mes/tcc\"",
	"CONFIG_TCC_CRTPREFIX=\"/usr/lib/mes\"",
	"CONFIG_TCC_ELFINTERP=\"/mes/loader\"",
	"CONFIG_TCC_LIBPATHS=\"/usr/lib/mes:/usr/lib/mes/tcc\"",
	"CONFIG_TCC_SYSINCLUDEPATHS=\"/usr/include/mes\"",
	"TCC_LIBGCC=\"/usr/lib/mes/libc.a\"",
]

## Compiles the fork with `compiler` and the library that it compiled. Only
## `tcc-mes` gets the directory of that library twice.
next : Str, Str -> Build(Build.Built)
next = |compiler, name| run({
	name,
	group: old.group,
	compiler,
	directory: old.tcc_dir,
	arguments: ["-g", "-v", "-static", "-o", Build.output_path(name), "-D", "BOOTSTRAP=1", "-D", "HAVE_FLOAT=1", "-D", "HAVE_BITFIELD=1", "-D", "HAVE_LONG_LONG=1", "-D", "HAVE_SETJMP=1", "-I", ".", "-I", "/usr/include/mes"]
		.concat(paths.concat(["TCC_LIBTCC1=\"libtcc1.a\"", "CONFIG_TCCBOOT=1", "CONFIG_TCC_STATIC=1", "CONFIG_USE_LIBGCC=1", "TCC_VERSION=\"0.9.26\"", "ONE_SOURCE=1"]).map(|define| ["-D", define]).join())
		.concat(["-L", "."])
		.concat(if (compiler == "tcc-mes") ["-L", "/${libdir}"] else [])
		.append("tcc.c"),
	inputs: old_sources.concat(headers).concat(installed(compiler)),
	output: name,
})

## Nothing in the chain links `getopt`, so only the last compiler compiles it.
getopt : List(Build(Build.Built))
getopt = [
	object(old, last, { name: "getopt.o", defines: [], path: "lib/posix/getopt.c", inputs: [] }),
	run({
		name: "${last}/libgetopt.a",
		group: old.group,
		compiler: last,
		directory: old.mes_dir,
		arguments: ["-ar", "cr", Build.output_path("libgetopt.a"), "getopt.o"],
		inputs: [made(last, "getopt.o", "${old.mes_dir}/getopt.o")],
		output: "libgetopt.a",
	}),
]

archive : Build(Build.Built)
archive = Build.fetch({
	name: "//tcc:${new.pkg}/archive",
	group: "source",
	url: "https://mirror.marwan.ma/savannah/tinycc/tcc-0.9.27.tar.bz2",
	digest: Sha256("de23af78fca90ce32dff2dd45b3432b2334740bb9bb7b05bf60fdbfc396ceb9c"),
	unpack: File,
})

unpacked : Build(Build.Built)
unpacked = Stage0.unpack({ name: "//tcc:${new.pkg}/source", group: new.group, archive: { producer: "//tcc:${new.pkg}/archive" } })

original : Str, Str -> Build.Input
original = |name, path| Build.artifact({ producer: "//tcc:${new.pkg}/source" }, "source/tcc-0.9.27/${name}", path)

new_tcctools : Build(Build.Built)
new_tcctools = patch(new, { file: "tcctools.c", original: original("tcctools.c", "tcctools.c"), pairs: ["remove-fileopen", "addback-fileopen"] })

## The first patch is for a kernel that live-bootstrap can start. The second
## keeps the linker from reading a relocation that is not there.
new_tccelf : Build(Build.Built)
new_tccelf = patch(new, { file: "tccelf.c", original: original("tccelf.c", "tccelf.c"), pairs: ["fiwix-paddr", "check-reloc-null"] })

new_sources : List(Build.Input)
new_sources = [
	Build.artifact({ producer: "//tcc:${new.pkg}/source" }, "source/tcc-0.9.27", new.tcc_dir),
	Build.overlay({ producer: "//tcc:${new.pkg}/tcctools.c" }, "tcctools.c", "${new.tcc_dir}/tcctools.c"),
	Build.overlay({ producer: "//tcc:${new.pkg}/tccelf.c" }, "tccelf.c", "${new.tcc_dir}/tccelf.c"),
	Build.text("", "${new.tcc_dir}/config.h"),
]

released : Build(Build.Built)
released = run({
	name: release,
	group: new.group,
	compiler: last,
	directory: new.tcc_dir,
	arguments: ["-v", "-static", "-o", Build.output_path(release)]
		.concat(paths.concat(["CONFIG_TCC_STATIC=1", "CONFIG_USE_LIBGCC=1", "TCC_VERSION=\"0.9.27\"", "ONE_SOURCE=1"]).map(|define| ["-D", define]).join())
		.append("tcc.c"),
	inputs: new_sources.concat(headers).concat(installed(last)),
	output: release,
})

## TinyCC 0.9.27 brings its own `libtcc1`.
new_libtcc1 : Build(Build.Built)
new_libtcc1 = run({
	name: "${release}/libtcc1.o",
	group: new.group,
	compiler: release,
	directory: new.mes_dir,
	arguments: ["-c", "-D", "TCC_TARGET_I386=1", "-o", Build.output_path("libtcc1.o"), "../tcc-0.9.27/lib/libtcc1.c"],
	inputs: new_sources.concat(mes_sources(new)),
	output: "libtcc1.o",
})

## The files of Mes's library, from live-bootstrap's script.
unified : List(Str)
unified = [
	"lib/ctype/isalnum.c",
	"lib/ctype/isalpha.c",
	"lib/ctype/isascii.c",
	"lib/ctype/iscntrl.c",
	"lib/ctype/isdigit.c",
	"lib/ctype/isgraph.c",
	"lib/ctype/islower.c",
	"lib/ctype/isnumber.c",
	"lib/ctype/isprint.c",
	"lib/ctype/ispunct.c",
	"lib/ctype/isspace.c",
	"lib/ctype/isupper.c",
	"lib/ctype/isxdigit.c",
	"lib/ctype/tolower.c",
	"lib/ctype/toupper.c",
	"lib/dirent/closedir.c",
	"lib/dirent/__getdirentries.c",
	"lib/dirent/opendir.c",
	"lib/linux/readdir.c",
	"lib/linux/access.c",
	"lib/linux/brk.c",
	"lib/linux/chdir.c",
	"lib/linux/chmod.c",
	"lib/linux/clock_gettime.c",
	"lib/linux/close.c",
	"lib/linux/dup2.c",
	"lib/linux/dup.c",
	"lib/linux/execve.c",
	"lib/linux/fcntl.c",
	"lib/linux/fork.c",
	"lib/linux/fsync.c",
	"lib/linux/fstat.c",
	"lib/linux/_getcwd.c",
	"lib/linux/getdents.c",
	"lib/linux/getegid.c",
	"lib/linux/geteuid.c",
	"lib/linux/getgid.c",
	"lib/linux/getpid.c",
	"lib/linux/getppid.c",
	"lib/linux/getrusage.c",
	"lib/linux/gettimeofday.c",
	"lib/linux/getuid.c",
	"lib/linux/ioctl.c",
	"lib/linux/ioctl3.c",
	"lib/linux/kill.c",
	"lib/linux/link.c",
	"lib/linux/lseek.c",
	"lib/linux/lstat.c",
	"lib/linux/malloc.c",
	"lib/linux/mkdir.c",
	"lib/linux/mknod.c",
	"lib/linux/nanosleep.c",
	"lib/linux/_open3.c",
	"lib/linux/pipe.c",
	"lib/linux/_read.c",
	"lib/linux/readlink.c",
	"lib/linux/rename.c",
	"lib/linux/rmdir.c",
	"lib/linux/setgid.c",
	"lib/linux/settimer.c",
	"lib/linux/setuid.c",
	"lib/linux/signal.c",
	"lib/linux/sigprogmask.c",
	"lib/linux/symlink.c",
	"lib/linux/stat.c",
	"lib/linux/time.c",
	"lib/linux/unlink.c",
	"lib/linux/waitpid.c",
	"lib/linux/wait4.c",
	"lib/linux/x86-mes-gcc/_exit.c",
	"lib/linux/x86-mes-gcc/syscall.c",
	"lib/linux/x86-mes-gcc/_write.c",
	"lib/math/ceil.c",
	"lib/math/fabs.c",
	"lib/math/floor.c",
	"lib/mes/abtod.c",
	"lib/mes/abtol.c",
	"lib/mes/__assert_fail.c",
	"lib/mes/assert_msg.c",
	"lib/mes/__buffered_read.c",
	"lib/mes/__init_io.c",
	"lib/mes/cast.c",
	"lib/mes/dtoab.c",
	"lib/mes/eputc.c",
	"lib/mes/eputs.c",
	"lib/mes/fdgetc.c",
	"lib/mes/fdgets.c",
	"lib/mes/fdputc.c",
	"lib/mes/fdputs.c",
	"lib/mes/fdungetc.c",
	"lib/mes/globals.c",
	"lib/mes/itoa.c",
	"lib/mes/ltoab.c",
	"lib/mes/ltoa.c",
	"lib/mes/__mes_debug.c",
	"lib/mes/mes_open.c",
	"lib/mes/ntoab.c",
	"lib/mes/oputc.c",
	"lib/mes/oputs.c",
	"lib/mes/search-path.c",
	"lib/mes/ultoa.c",
	"lib/mes/utoa.c",
	"lib/posix/alarm.c",
	"lib/posix/buffered-read.c",
	"lib/posix/execl.c",
	"lib/posix/execlp.c",
	"lib/posix/execv.c",
	"lib/posix/execvp.c",
	"lib/posix/getcwd.c",
	"lib/posix/getenv.c",
	"lib/posix/isatty.c",
	"lib/posix/mktemp.c",
	"lib/posix/open.c",
	"lib/posix/pathconf.c",
	"lib/posix/raise.c",
	"lib/posix/sbrk.c",
	"lib/posix/setenv.c",
	"lib/posix/sleep.c",
	"lib/posix/unsetenv.c",
	"lib/posix/wait.c",
	"lib/posix/write.c",
	"lib/stdio/clearerr.c",
	"lib/stdio/fclose.c",
	"lib/stdio/fdopen.c",
	"lib/stdio/feof.c",
	"lib/stdio/ferror.c",
	"lib/stdio/fflush.c",
	"lib/stdio/fgetc.c",
	"lib/stdio/fgets.c",
	"lib/stdio/fileno.c",
	"lib/stdio/fopen.c",
	"lib/stdio/fprintf.c",
	"lib/stdio/fputc.c",
	"lib/stdio/fputs.c",
	"lib/stdio/fread.c",
	"lib/stdio/freopen.c",
	"lib/stdio/fscanf.c",
	"lib/stdio/fseek.c",
	"lib/stdio/ftell.c",
	"lib/stdio/fwrite.c",
	"lib/stdio/getc.c",
	"lib/stdio/getchar.c",
	"lib/stdio/perror.c",
	"lib/stdio/printf.c",
	"lib/stdio/putc.c",
	"lib/stdio/putchar.c",
	"lib/stdio/remove.c",
	"lib/stdio/snprintf.c",
	"lib/stdio/sprintf.c",
	"lib/stdio/sscanf.c",
	"lib/stdio/ungetc.c",
	"lib/stdio/vfprintf.c",
	"lib/stdio/vfscanf.c",
	"lib/stdio/vprintf.c",
	"lib/stdio/vsnprintf.c",
	"lib/stdio/vsprintf.c",
	"lib/stdio/vsscanf.c",
	"lib/stdlib/abort.c",
	"lib/stdlib/abs.c",
	"lib/stdlib/alloca.c",
	"lib/stdlib/atexit.c",
	"lib/stdlib/atof.c",
	"lib/stdlib/atoi.c",
	"lib/stdlib/atol.c",
	"lib/stdlib/calloc.c",
	"lib/stdlib/__exit.c",
	"lib/stdlib/exit.c",
	"lib/stdlib/free.c",
	"lib/stdlib/mbstowcs.c",
	"lib/stdlib/puts.c",
	"lib/stdlib/qsort.c",
	"lib/stdlib/realloc.c",
	"lib/stdlib/strtod.c",
	"lib/stdlib/strtof.c",
	"lib/stdlib/strtol.c",
	"lib/stdlib/strtold.c",
	"lib/stdlib/strtoll.c",
	"lib/stdlib/strtoul.c",
	"lib/stdlib/strtoull.c",
	"lib/string/bcmp.c",
	"lib/string/bcopy.c",
	"lib/string/bzero.c",
	"lib/string/index.c",
	"lib/string/memchr.c",
	"lib/string/memcmp.c",
	"lib/string/memcpy.c",
	"lib/string/memmem.c",
	"lib/string/memmove.c",
	"lib/string/memset.c",
	"lib/string/rindex.c",
	"lib/string/strcat.c",
	"lib/string/strchr.c",
	"lib/string/strcmp.c",
	"lib/string/strcpy.c",
	"lib/string/strcspn.c",
	"lib/string/strdup.c",
	"lib/string/strerror.c",
	"lib/string/strlen.c",
	"lib/string/strlwr.c",
	"lib/string/strncat.c",
	"lib/string/strncmp.c",
	"lib/string/strncpy.c",
	"lib/string/strpbrk.c",
	"lib/string/strrchr.c",
	"lib/string/strspn.c",
	"lib/string/strstr.c",
	"lib/string/strupr.c",
	"lib/stub/atan2.c",
	"lib/stub/bsearch.c",
	"lib/stub/chown.c",
	"lib/stub/__cleanup.c",
	"lib/stub/cos.c",
	"lib/stub/ctime.c",
	"lib/stub/exp.c",
	"lib/stub/fpurge.c",
	"lib/stub/freadahead.c",
	"lib/stub/frexp.c",
	"lib/stub/getgrgid.c",
	"lib/stub/getgrnam.c",
	"lib/stub/getlogin.c",
	"lib/stub/getpgid.c",
	"lib/stub/getpgrp.c",
	"lib/stub/getpwnam.c",
	"lib/stub/getpwuid.c",
	"lib/stub/gmtime.c",
	"lib/stub/ldexp.c",
	"lib/stub/localtime.c",
	"lib/stub/log.c",
	"lib/stub/mktime.c",
	"lib/stub/modf.c",
	"lib/stub/mprotect.c",
	"lib/stub/pclose.c",
	"lib/stub/popen.c",
	"lib/stub/pow.c",
	"lib/stub/putenv.c",
	"lib/stub/rand.c",
	"lib/stub/realpath.c",
	"lib/stub/rewind.c",
	"lib/stub/setbuf.c",
	"lib/stub/setgrent.c",
	"lib/stub/setlocale.c",
	"lib/stub/setvbuf.c",
	"lib/stub/sigaction.c",
	"lib/stub/sigaddset.c",
	"lib/stub/sigblock.c",
	"lib/stub/sigdelset.c",
	"lib/stub/sigemptyset.c",
	"lib/stub/sigsetmask.c",
	"lib/stub/sin.c",
	"lib/stub/sys_siglist.c",
	"lib/stub/system.c",
	"lib/stub/sqrt.c",
	"lib/stub/strftime.c",
	"lib/stub/times.c",
	"lib/stub/ttyname.c",
	"lib/stub/umask.c",
	"lib/stub/utime.c",
	"lib/x86-mes-gcc/setjmp.c",
]
