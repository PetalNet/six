import LiveBootstrap
import Stage0
import Tcc
import pf.Build

## Runs live-bootstrap's steps after `make-3.82`, each as one action that runs
## the step's own script: `pass1.kaem` with kaem until Bash is built, and then
## `helpers.sh` with Bash.
##
## The root of each action is made of layers. One has what the earlier stages
## installed in `/usr`. Each step adds one with what it installs, and sees those
## of the steps before it. A layer is a kept tree, which holds links, such as
## `/bin` to `usr/bin`.
Steps := [].{
	builds : List(Build(Build.Built))
	builds = [transcriber, base, Steps.hello]
		.concat(distfiles.map(distfile))
		.concat(steps.map_with_index(|step, i| run(step, steps.take_first(i))))

	## Has the last TinyCC compile a program with musl, and runs it.
	hello : Build(Build.Built)
	hello = Build.task(
		"//steps:hello",
		"steps",
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/bash", "-ec", "tcc -version\ntcc -static -o /tmp/hello /hello.c\n/tmp/hello\n"],
			env: [{ name: "PATH", value: "/usr/bin" }],
			inputs: layers(steps).concat([Build.text("#include <stdio.h>\n#include <stdint.h>\n\nint main(void) {\n\tuint64_t steps = 22;\n\tprintf(\"Hello from musl, %llu steps after a seed of 181 bytes.\\n\", steps);\n\treturn 0;\n}\n", "hello.c")]),
			output: "musl-hello",
		}),
	)
}

## A step of live-bootstrap's manifest.
Step : [
	## Runs `pass1.kaem`, which installs `installs` into the root.
	Kaem({ pkg : Str, sources : List(Str), installs : List(Str) }),

	## Makes the links of `improve/merged_usr.sh`.
	MergedUsr,

	## Has `helpers.sh` build `pkg` with `script`, as the package `tarball`.
	## `musl` says whether `improve/musl_target.sh` has run.
	Bash({ pkg : Str, script : Str, tarball : Str, sources : List(Str), musl : Bool }),
]

steps : List(Step)
steps = [
	Kaem({ pkg: "patch-2.5.9", sources: ["patch-2.5.9.tar.gz"], installs: ["patch"] }),
	Kaem({ pkg: "gzip-1.2.4", sources: ["gzip-1.2.4.tar.gz"], installs: ["gzip", "gunzip"] }),
	Kaem({ pkg: "tar-1.12", sources: ["tar-1.12.tar.gz"], installs: ["tar"] }),
	Kaem({ pkg: "sed-4.0.9", sources: ["sed-4.0.9.tar.gz"], installs: ["sed"] }),
	Kaem({ pkg: "bzip2-1.0.8", sources: ["bzip2-1.0.8.tar.gz"], installs: ["bzip2", "bunzip2"] }),
	Kaem({ pkg: "coreutils-5.0", sources: ["coreutils-5.0.tar.bz2"], installs: coreutils }),
	Kaem({ pkg: "oyacc-6.6", sources: ["oyacc-6.6.tar.gz"], installs: ["yacc", "yyfix"] }),
	Kaem({ pkg: "bash-2.05b", sources: ["bash-2.05b.tar.gz"], installs: ["bash", "sh"] }),
	MergedUsr,
	Bash({ pkg: "tcc-0.9.27", script: "pass2.sh", tarball: "tcc-0.9.27_0", sources: ["tcc-0.9.27.tar.bz2"], musl: Bool.False }),
	Bash({ pkg: "musl-1.1.24", script: "pass1.sh", tarball: "musl-1.1.24_0", sources: ["musl-1.1.24.tar.gz"], musl: Bool.True }),
	Bash({ pkg: "tcc-0.9.27", script: "pass3.sh", tarball: "tcc-0.9.27_1", sources: ["tcc-0.9.27.tar.bz2"], musl: Bool.True }),
	Bash({ pkg: "musl-1.1.24", script: "pass2.sh", tarball: "musl-1.1.24_1", sources: ["musl-1.1.24.tar.gz"], musl: Bool.True }),
	Bash({ pkg: "tcc-0.9.27", script: "pass4.sh", tarball: "tcc-0.9.27_2", sources: ["tcc-0.9.27.tar.bz2"], musl: Bool.True }),
]

## What `coreutils-5.0.checksums` lists, which is what the step installs.
coreutils : List(Str)
coreutils = ["install", "basename", "cat", "chmod", "cksum", "cp", "csplit", "cut", "dirname", "echo", "expand", "expr", "factor", "false", "fmt", "fold", "head", "hostname", "id", "join", "kill", "link", "ln", "logname", "mkfifo", "mkdir", "mknod", "nl", "od", "paste", "pathchk", "pr", "printf", "ptx", "pwd", "readlink", "rmdir", "seq", "sleep", "sort", "split", "sum", "tail", "tee", "tr", "tsort", "unexpand", "uniq", "unlink", "wc", "whoami", "tac", "test", "touch", "true", "yes", "ls", "md5sum", "mv", "rm", "sha1sum"]

## The task of a step.
task : Step -> Str
task = |step| match step {
	Kaem({ pkg, .. }) => "//steps:${pkg}"
	MergedUsr => "//steps:merged-usr"
	Bash({ tarball, .. }) => "//steps:${tarball}"
}

## The layers that a step sees: the earlier stages' and each earlier step's.
layers : List(Step) -> List(Build.Input)
layers = |earlier| [Build.overlay({ producer: "//steps:base" }, "root", "")]
	.concat(earlier.map(|step| Build.overlay({ producer: task(step) }, "root", "")))
	.concat(Tcc.headers)

run : Step, List(Step) -> Build(Build.Built)
run = |step, earlier| match step {
	Kaem({ pkg, sources, installs }) => Build.task(
		task(step),
		"steps",
		Run({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/kaem", "--verbose", "--strict", "--file", "/steps/run.kaem"],
			env: [],
			inputs: layers(earlier)
				.concat(sources.map(source))
				.concat([
					LiveBootstrap.file("steps/${pkg}", "steps/${pkg}"),
					Build.text(
						# As `script-generator` starts a step, and then what the step installed.
						lines(
							["set -ex", "cd /steps"].concat(config).concat(env).concat(["pkg=${pkg}", "cd \${pkg}", "kaem --file pass1.kaem", "cd ..", "mkdir -p /tmp/out/root/usr/bin"])
								.concat(installs.map(|name| "cp /usr/bin/${name} /tmp/out/root/usr/bin/${name}\nchmod 755 /tmp/out/root/usr/bin/${name}")),
						),
						"steps/run.kaem",
					),
				]),
			outputs: [Build.tree("root", "")],
		}),
	)
	MergedUsr => Build.task(
		task(step),
		"steps",
		Run({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/kaem", "--verbose", "--strict", "--file", "/links.kaem"],
			env: [{ name: "PATH", value: "/usr/bin" }],
			inputs: layers(earlier).concat([Build.text("mkdir -p /tmp/out/root/usr\nln -s bin /tmp/out/root/usr/sbin\nln -s usr/bin /tmp/out/root/bin\nln -s usr/lib /tmp/out/root/lib\nln -s usr/sbin /tmp/out/root/sbin\n", "links.kaem")]),
			outputs: [Build.tree("root", "")],
		}),
	)
	Bash({ pkg, script, tarball, sources, musl }) => Build.task(
		task(step),
		"steps",
		Run({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/bash", "/steps/run.sh", pkg, script, tarball],
			env: [],
			inputs: layers(earlier)
				.concat(sources.map(source))
				.concat(earlier.map(packaged).join())
				.concat([
					LiveBootstrap.file("steps/${pkg}", "steps/${pkg}"),
					LiveBootstrap.file("steps/helpers.sh", "steps/helpers.sh"),
					LiveBootstrap.file("steps/SHA256SUMS.pkgs", "steps/SHA256SUMS.pkgs"),
					Build.text(lines(config), "steps/bootstrap.cfg"),
					Build.text(lines(if (musl) env.concat(env_bash).drop_if(|line| line.starts_with("LIBDIR")).concat(env_musl) else env.concat(env_bash)), "steps/env"),
					# As `script-generator` starts a step. The package is the layer.
					Build.text(
						\\set -e
						\\cd /steps
						\\. ./bootstrap.cfg
						\\. ./env
						\\. ./helpers.sh
						\\mkdir -p /external/repo
						\\build "$1" "$2"
						\\cp "/external/repo/$3.tar.bz2" /tmp/out/package.tar.bz2
						\\mkdir /tmp/out/root
						\\cd /tmp/out/root
						\\bzip2 -dc /tmp/out/package.tar.bz2 | tar -xpf -
						\\
						,
						"steps/run.sh",
					),
				]),
			outputs: [Build.tree("root", ""), Build.output("package.tar.bz2", "package.tar.bz2")],
		}),
	)
}

## An earlier step's tarball, where `helpers.sh` counts the builds of each.
packaged : Step -> List(Build.Input)
packaged = |step| match step {
	Bash({ tarball, .. }) => [Build.artifact({ producer: task(step) }, "package.tar.bz2", "external/repo/${tarball}.tar.bz2")]
	_ => []
}

lines : List(Str) -> Str
lines = |all| Str.join_with(all.concat([""]), "\n")

## What `rootfs.py` writes to `bootstrap.cfg` for a build in a chroot.
config : List(Str)
config = [
	"ARCH=x86",
	"ARCH_DIR=x86",
	"FORCE_TIMESTAMPS=False",
	"CHROOT=True",
	"UPDATE_CHECKSUMS=False",
	"JOBS=4",
	"SWAP_SIZE=0",
	"FINAL_JOBS=4",
	"INTERNAL_CI=False",
	"INTERACTIVE=False",
	"QEMU=False",
	"BARE_METAL=False",
	"DISK=sda1",
	"KERNEL_BOOTSTRAP=False",
	"BUILD_KERNELS=False",
	"CONFIGURATOR=False",
	"MIRRORS_LEN=0",
]

## live-bootstrap's `steps/env`.
env : List(Str)
env = [
	"DISTFILES=/external/distfiles",
	"PREFIX=/usr",
	"BINDIR=\${PREFIX}/bin",
	"LIBDIR=\${PREFIX}/lib/mes",
	"INCDIR=\${PREFIX}/include/mes",
	"SRCDIR=/steps",
	"TMPDIR=/tmp",
	"PATH=\${BINDIR}:/\${ARCH_DIR}/bin",
]

## What `improve/update_env.sh` adds to it.
env_bash : List(Str)
env_bash = [
	"export PATH=\${PREFIX}/bin",
	"PREFIX=\${PREFIX}",
	"LIBDIR=\${LIBDIR}",
	"DESTDIR=\${DESTDIR}",
	"DISTFILES=\${DISTFILES}",
	"SRCDIR=\${SRCDIR}",
	"MAKEJOBS=-j\${JOBS}",
	"export HOME=/tmp",
	"export SOURCE_DATE_EPOCH=0",
	"export KBUILD_BUILD_TIMESTAMP='@0'",
	"export SHELL=/usr/bin/bash",
	"DESTDIR=/tmp/destdir",
]

## What `improve/musl_target.sh` adds, after it removes the lines that set
## `LIBDIR`.
env_musl : List(Str)
env_musl = ["LIBDIR=/usr/lib/i686-unknown-linux-musl", "TARGET=i686-unknown-linux-musl"]

## The archives that the steps unpack, with the hashes of their `sources`
## files. The URLs are those, or a mirror where that one redirects.
distfiles : List((Str, Str, Str))
distfiles = [
	("patch-2.5.9.tar.gz", "https://mirrors.kernel.org/gnu/patch/patch-2.5.9.tar.gz", "ecb5c6469d732bcf01d6ec1afe9e64f1668caba5bfdb103c28d7f537ba3cdb8a"),
	("gzip-1.2.4.tar.gz", "https://mirrors.kernel.org/gnu/gzip/gzip-1.2.4.tar.gz", "1ca41818a23c9c59ef1d5e1d00c0d5eaa2285d931c0fb059637d7c0cc02ad967"),
	("tar-1.12.tar.gz", "https://mirrors.kernel.org/gnu/tar/tar-1.12.tar.gz", "c6c37e888b136ccefab903c51149f4b7bd659d69d4aea21245f61053a57aa60a"),
	("sed-4.0.9.tar.gz", "https://mirrors.kernel.org/gnu/sed/sed-4.0.9.tar.gz", "c365874794187f8444e5d22998cd5888ffa47f36def4b77517a808dec27c0600"),
	("bzip2-1.0.8.tar.gz", "https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz", "ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269"),
	("coreutils-5.0.tar.bz2", "https://mirrors.kernel.org/gnu/coreutils/coreutils-5.0.tar.bz2", "c25b36b8af6e0ad2a875daf4d6196bd0df28a62be7dd252e5f99a4d5d7288d95"),
	("oyacc-6.6.tar.gz", "https://files.bootstrapping.world/oyacc-6.6.tar.gz", "eb0866e740b79bd3a23e0ca47885eb3148aab18d77a4bedba96e979d8b4ebfe1"),
	("bash-2.05b.tar.gz", "https://mirrors.kernel.org/gnu/bash/bash-2.05b.tar.gz", "ba03d412998cc54bd0b0f2d6c32100967d3137098affdc2d32e6e7c11b163fe4"),
	("tcc-0.9.27.tar.bz2", "https://mirror.marwan.ma/savannah/tinycc/tcc-0.9.27.tar.bz2", "de23af78fca90ce32dff2dd45b3432b2334740bb9bb7b05bf60fdbfc396ceb9c"),
	("musl-1.1.24.tar.gz", "https://files.bootstrapping.world/musl-1.1.24.tar.gz", "1370c9a812b2cf2a7d92802510cca0058cc37e66a7bedd70051f0a34015022a3"),
]

distfile : (Str, Str, Str) -> Build(Build.Built)
distfile = |(name, url, sha256)| Build.fetch({ name: "//steps:distfiles/${name}", group: "source", url, digest: Sha256(sha256), unpack: File })

## An archive where the steps look for it.
source : Str -> Build.Input
source = |name| Build.artifact({ producer: "//steps:distfiles/${name}" }, "source", "external/distfiles/${name}")

## `checksum-transcriber`, which writes a step's `sources` in the form that
## `sha256sum` checks.
transcriber : Build(Build.Built)
transcriber = Stage0.compile({
	name: "//steps:checksum-transcriber",
	group: "steps",
	file: "src/checksum-transcriber.c",
	inputs: [LiveBootstrap.file("steps/checksum-transcriber-1.0/src/checksum-transcriber.c", "src/checksum-transcriber.c")],
	output: "checksum-transcriber",
})

## What the earlier stages have in `/usr`, as live-bootstrap does when it
## starts on `make-3.82`.
installed : List(Build.Input)
installed = Stage0.answered.map(|name| Stage0.file("x86/bin/${name}", "usr/bin/${name}"))
	.concat([
		Build.artifact({ producer: "//steps:checksum-transcriber" }, "checksum-transcriber", "usr/bin/checksum-transcriber"),
		Build.artifact({ producer: "//tcc:simple-patch" }, "simple-patch", "usr/bin/simple-patch"),
		Build.artifact({ producer: "//make:make" }, "make", "usr/bin/make"),
	])
	.concat(Tcc.files)

place : Build.Input -> Str
place = |input| match input {
	Source({ path, .. }) => path
	Artifact({ path, .. }) => path
	Text({ path, .. }) => path
	Outline({ path, .. }) => path
}

## The first layer: a copy of each of those files, and the checks of the
## hashes that live-bootstrap has for them.
base : Build(Build.Built)
base = Build.task(
	"//steps:base",
	"steps",
	Run({
		toolchain: Build.inputs_as_root,
		argv: ["/usr/bin/kaem", "--verbose", "--strict", "--file", "/base.kaem"],
		env: [{ name: "PATH", value: "/usr/bin" }],
		inputs: installed.concat([
			Build.text("3b43fcfe665d48c7041292bc78b3de0c5e7fe17fab425837bc5c596856d20bf8  /usr/bin/checksum-transcriber\n", "checksums"),
			Build.text(
				lines(
					["sha256sum -c /checksums", "mkdir -p /tmp/out/root/usr/bin /tmp/out/root/usr/lib/mes/tcc"]
						.concat(installed.map(place).map(|path| "cp /${path} /tmp/out/root/${path}\nchmod 755 /tmp/out/root/${path}")),
				),
				"base.kaem",
			),
		]),
		outputs: [Build.tree("root", "")],
	}),
)
