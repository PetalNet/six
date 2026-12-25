import Mes
import Stage0
import pf.Build

## Compiles [TinyCC](https://bellard.org/tcc/) with MesCC, which is the first
## part of live-bootstrap's `steps/tcc-0.9.26/pass1.kaem`. The sources are a
## fork of TinyCC 0.9.26 that MesCC can compile.
Tcc := [].{
	builds : List(Build(Build.Built))
	builds = [source, step(patcher), simple_patch, tcctools, assembly, Tcc.mes, Tcc.checked].concat(patches.map(|name| step("tcc-0.9.26/simple-patches/${name}")))

	## `tcc-mes`, which looks for its headers and libraries in `/usr`, where
	## live-bootstrap installs Mes's.
	mes : Build(Build.Built)
	mes = Mes.mescc(
		["--base-address", "0x08048000", "-o", "tcc-mes", "../tcc.s", "-l", "c+tcc"],
		{ name: "//tcc:tcc-mes", group: "tcc", arena, inputs: Mes.libraries.concat([empty_config, Build.artifact({ producer: "//tcc:tcc.s" }, "build/tcc.s", "tcc.s")]) },
	)

	## Compares what the steps made with live-bootstrap's hashes, and runs
	## `tcc-mes`.
	checked : Build(Build.Built)
	checked = Build.task(
		"//tcc:checksums",
		"tcc",
		Capture({
			toolchain: Build.no_toolchain,
			argv: ["./bin/kaem", "--verbose", "--strict", "--file", "check.kaem"],
			env: [{ name: "PATH", value: "/tmp/work/bin" }],
			inputs: [
				tool("kaem"),
				tool("sha256sum"),
				Build.artifact({ producer: "//tcc:tcc-mes" }, "build/tcc-mes", "usr/bin/tcc-mes"),
				Build.artifact({ producer: "//tcc:simple-patch" }, "simple-patch", "usr/bin/simple-patch"),
				Build.text(
					\\887c9270655ceb8a07b7b244d893ba9d0377d66bacd85b4cf9ceb28e5884000f  usr/bin/simple-patch
					\\2b15c85f1a3be3772e158e4c9aa4a8fd8daae098ed0fc39a4649a2d76bf7b5a2  usr/bin/tcc-mes
					\\
					,
					"checksums",
				),
				Build.text("sha256sum -c checksums\n./usr/bin/tcc-mes -version\n", "check.kaem"),
			],
			output: "checked",
		}),
	)
}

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

patches = ["remove-fileopen.before", "remove-fileopen.after", "addback-fileopen.before", "addback-fileopen.after"]

simple_patch : Build(Build.Built)
simple_patch = Stage0.compile({ name: "//tcc:simple-patch", group: "tcc", file: "src/simple-patch.c", inputs: [stepped(patcher, "src/simple-patch.c")], output: "simple-patch" })

## `tcc -ar` opened the archive that it writes before it had read its
## arguments. The patches move that.
tcctools : Build(Build.Built)
tcctools = Build.task(
	"//tcc:tcctools.c",
	"tcc",
	Run({
		toolchain: Build.no_toolchain,
		argv: ["./bin/kaem", "--verbose", "--strict", "--file", "patch.kaem"],
		env: [{ name: "PATH", value: "/tmp/work/bin" }],
		inputs: [
			tool("kaem"),
			tool("cp"),
			Build.artifact({ producer: "//tcc:simple-patch" }, "simple-patch", "bin/simple-patch"),
			Build.artifact({ producer: "//tcc:source" }, "source/tcctools.c", "tcctools.c"),
			Build.text(
				\\cp tcctools.c /tmp/out/tcctools.c
				\\simple-patch /tmp/out/tcctools.c patches/remove-fileopen.before patches/remove-fileopen.after
				\\simple-patch /tmp/out/tcctools.c patches/addback-fileopen.before patches/addback-fileopen.after
				\\
				,
				"patch.kaem",
			),
		].concat(patches.map(|name| stepped("tcc-0.9.26/simple-patches/${name}", "patches/${name}"))),
		outputs: [Build.output("tcctools.c", "tcctools.c")],
	}),
)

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
			Build.overlay({ producer: "//tcc:tcctools.c" }, "tcctools.c", "tcc/tcctools.c"),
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
