import Distfiles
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
## `/bin` to `usr/bin`, and can take a file of an earlier layer away.
Steps := [].{
	builds : List(Build(Build.Built))
	builds = [transcriber, base, Steps.hello].concat(steps.map_with_index(run).join())

	## The root that the last step leaves: every layer.
	root : List(Build.Input)
	root = layers(steps.len())

	## Has the last GCC compile a C++ program with musl, and runs it.
	hello : Build(Build.Built)
	hello = Build.task(
		"//steps:hello",
		"steps",
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/bash", "-ec", "g++ -std=c++11 -static -o /tmp/hello /hello.cc\n/tmp/hello\n"],
			env: [{ name: "PATH", value: "/usr/bin" }],
			inputs: layers(steps.len()).concat([
				Build.text(
					\\#include <iostream>
					\\
					\\int main() {
					\\    auto seed = 181;
					\\    std::cout << "Hello from g++ " << __VERSION__ << " and musl, from a seed of " << seed << " bytes." << std::endl;
					\\    return 0;
					\\}
					\\
					,
					"hello.cc",
				),
			]),
			output: "musl-hello",
		}),
	)
}

## A directive of live-bootstrap's manifest that changes what a later step
## sees. The others are of no use here: they make directories that the inputs
## bring, or delete files that no later action gets.
Step : [
	## `build:` before Bash. Runs `pass1.kaem`, which puts `installs` in
	## `/usr/bin`.
	Kaem({ pkg : Str, installs : List(Str) }),

	## `improve: merged_usr`, which links `/bin` and the like into `/usr`.
	MergedUsr,

	## `improve: musl_target`, which changes `LIBDIR` for the steps after it.
	MuslTarget,

	## `build:` with Bash. `helpers.sh` runs the script for this build of the
	## package, and packs what that installs.
	Build(Str),

	## `uninstall:`. The layer takes away the files that `helpers.sh` removes.
	Uninstall(List(Str)),

	## `improve: finalize_fhs`, which writes `/etc/passwd` and the like.
	Fhs,
]

steps : List(Step)
steps = [
	Kaem({ pkg: "patch-2.5.9", installs: ["patch"] }),
	Kaem({ pkg: "gzip-1.2.4", installs: ["gzip", "gunzip"] }),
	Kaem({ pkg: "tar-1.12", installs: ["tar"] }),
	Kaem({ pkg: "sed-4.0.9", installs: ["sed"] }),
	Kaem({ pkg: "bzip2-1.0.8", installs: ["bzip2", "bunzip2"] }),
	Kaem({ pkg: "coreutils-5.0", installs: coreutils }),
	Kaem({ pkg: "oyacc-6.6", installs: ["yacc", "yyfix"] }),
	Kaem({ pkg: "bash-2.05b", installs: ["bash", "sh"] }),
	MergedUsr,
	Build("tcc-0.9.27"),
	MuslTarget,
	Build("musl-1.1.24"),
	Build("tcc-0.9.27"),
	Build("musl-1.1.24"),
	Build("tcc-0.9.27"),
	Build("grep-2.4"),
	Build("musl-1.1.24"),
	Build("sed-4.0.9"),
	Build("bzip2-1.0.8"),
	Build("m4-1.4.7"),
	Build("heirloom-devtools-070527"),
	Build("flex-2.5.11"),
	Build("flex-2.6.4"),
	Uninstall(["heirloom-devtools-070527"]),
	Build("bison-3.4.1"),
	Build("bison-3.4.1"),
	Build("bison-3.4.1"),
	Build("diffutils-2.7"),
	Build("coreutils-5.0"),
	Build("coreutils-6.10"),
	Build("gawk-3.0.4"),
	Build("perl-5.000"),
	Build("perl-5.003"),
	Build("perl5.004-05"),
	Build("perl5.005-03"),
	Build("perl-5.6.2"),
	Uninstall(["perl-5.000", "perl-5.003", "perl5.004-05", "perl5.005-03"]),
	Build("autoconf-2.52"),
	Build("automake-1.6.3"),
	Build("automake-1.6.3"),
	Build("autoconf-2.53"),
	Build("automake-1.7"),
	Build("autoconf-2.54"),
	Build("autoconf-2.55"),
	Build("automake-1.7.8"),
	Build("autoconf-2.57"),
	Build("autoconf-2.59"),
	Build("automake-1.8.5"),
	Build("help2man-1.36.4"),
	Build("autoconf-2.61"),
	Build("automake-1.9.6"),
	Build("automake-1.10.3"),
	Build("autoconf-2.64"),
	Build("automake-1.11.2"),
	Build("autoconf-2.69"),
	Build("libtool-2.2.4"),
	Build("automake-1.15.1"),
	Build("binutils-2.30"),
	Build("musl-1.1.24"),
	Build("tcc-0.9.27"),
	Build("gcc-4.0.4"),
	Build("findutils-4.2.33"),
	Build("musl-1.2.5"),
	Build("linux-headers-4.14.341-openela"),
	Build("gcc-4.0.4"),
	Build("util-linux-2.19.1"),
	Build("e2fsprogs-1.45.7"),
	Build("dhcpcd-10.0.1"),
	Build("kbd-1.15"),
	Build("make-3.82"),
	Build("ed-1.4"),
	Build("bc-1.08.1"),
	Fhs,
	Build("musl-1.2.5"),
	Build("curl-8.17.0"),
	Build("bash-5.2.15"),
	Build("xz-5.6.4"),
	Build("file-5.44"),
	Build("libtool-2.4.7"),
	Build("tar-1.34"),
	Build("coreutils-9.4"),
	Build("pkg-config-0.29.2"),
	Build("make-4.2.1"),
	Build("gmp-6.2.1"),
	Build("autoconf-archive-2021.02.19"),
	Build("mpfr-4.1.0"),
	Build("mpc-1.2.1"),
	Build("flex-2.5.33"),
	Build("bison-2.3"),
	Build("zlib-1.3.1"),
	Build("dist-3.5"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.8.9"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.12.5"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.15.7"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.16.3"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.17.2"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.17.4"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.18.4"),
	Build("automake-1.16.3"),
	Build("autoconf-2.71"),
	Build("bison-3.6.4"),
	Build("bison-3.7.6"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.22.4"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.24.4"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.30.3"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.36.3"),
	Build("bison-3.8.2"),
	Build("perl-Devel-Tokenizer-C-0.11"),
	Build("perl-5.42.0"),
	Uninstall(["perl-5.6.2", "perl-5.8.9"]),
	Build("openssl-3.6.0"),
	Build("ca-certificates-3.119.1"),
	Build("curl-8.17.0"),
	Build("patch-2.8"),
	Build("gcc-4.7.4"),
	Build("binutils-2.41"),
	Build("musl-1.2.5"),
	Build("python-2.0.1"),
	Build("python-2.0.1"),
	Build("python-2.3.7"),
	Build("python-2.3.7"),
	Build("gperf-3.3"),
	Build("gettext-0.26"),
	Build("perl-Text-CSV-2.06"),
	Build("texinfo-7.2"),
	Build("libffi-3.5.2"),
	Build("python-2.5.6"),
	Build("python-3.1.5"),
	Build("python-3.1.5"),
	Build("python-3.3.7"),
	Build("python-3.4.10"),
	Build("python-3.8.16"),
	Build("python-3.11.1"),
	Uninstall(["python-2.0.1", "python-2.3.7", "python-3.1.5", "python-3.3.7", "python-3.4.10", "python-3.8.16"]),
	Build("libunistring-1.4.1"),
	Build("gc-8.2.12"),
	Build("guile-3.0.11"),
	Build("which-2.23"),
	Build("grep-3.12"),
	Build("sed-4.8"),
	Build("autogen-5.18.16"),
	Build("gcc-10.5.0"),
]

## What `coreutils-5.0.checksums` lists, which is what the step installs.
coreutils : List(Str)
coreutils = ["install", "basename", "cat", "chmod", "cksum", "cp", "csplit", "cut", "dirname", "echo", "expand", "expr", "factor", "false", "fmt", "fold", "head", "hostname", "id", "join", "kill", "link", "ln", "logname", "mkfifo", "mkdir", "mknod", "nl", "od", "paste", "pathchk", "pr", "printf", "ptx", "pwd", "readlink", "rmdir", "seq", "sleep", "sort", "split", "sum", "tail", "tee", "tr", "tsort", "unexpand", "uniq", "unlink", "wc", "whoami", "tac", "test", "touch", "true", "yes", "ls", "md5sum", "mv", "rm", "sha1sum"]

before : U64 -> List(Step)
before = |i| steps.take_first(i)

## The packages that the Bash steps before step `i` made, such as
## `musl-1.1.24_1`. The number is how many packages had that name before, by
## its first letters, which is how `helpers.sh` counts them.
packed : U64 -> List(Str)
packed = |i| before(i).map_with_index(
	|step, j| match step {
		Build(pkg) => ["${pkg}_${revision(pkg, j).to_str()}"]
		_ => []
	},
).join()

revision : Str, U64 -> U64
revision = |pkg, i| before(i).keep_if(
	|step| match step {
		Build(earlier) => earlier.starts_with(pkg)
		_ => Bool.False
	},
).len()

## Which script a build runs: `pass1.sh` for the first of a package, and so on.
## The stages before these steps built two of the packages once.
pass : Str, U64 -> U64
pass = |pkg, i| (if (["tcc-0.9.27", "make-3.82"].contains(pkg)) 2 else 1) + before(i).keep_if(
	|step| match step {
		Build(earlier) => earlier == pkg
		Kaem({ pkg: earlier, .. }) => earlier == pkg
		_ => Bool.False
	},
).len()

## The task of step `i`, or nothing for a step without one.
task : Step, U64 -> List(Str)
task = |step, i| match step {
	Kaem({ pkg, .. }) => ["//steps:${pkg}"]
	MergedUsr => ["//steps:merged-usr"]
	MuslTarget => []
	Build(pkg) => ["//steps:${pkg}_${revision(pkg, i).to_str()}"]
	Uninstall(pkgs) => ["//steps:uninstall-${pkgs.first() ?? ""}"]
	Fhs => ["//steps:fhs"]
}

## The layers that step `i` sees: the earlier stages' and each earlier step's.
layers : U64 -> List(Build.Input)
layers = |i| [Build.overlay({ producer: "//steps:base" }, "root", "")]
	.concat(before(i).map_with_index(task).join().map(|name| Build.overlay({ producer: name }, "root", "")))
	.concat(Tcc.headers)

## What Bash needs to run `helpers.sh` in step `i`: live-bootstrap's settings as
## they are by then, and a file for each earlier package of the names `pkgs`,
## which `helpers.sh` counts.
helpers : U64, List(Str), (Str -> Build.Input) -> List(Build.Input)
helpers = |i, pkgs, earlier| {
	musl = !before(i).keep_if(
		|step| match step {
			MuslTarget => Bool.True
			_ => Bool.False
		},
	).is_empty()
	[
		LiveBootstrap.file("steps/helpers.sh", "steps/helpers.sh"),
		LiveBootstrap.file("steps/SHA256SUMS.pkgs", "steps/SHA256SUMS.pkgs"),
		Build.text(lines(config), "steps/bootstrap.cfg"),
		Build.text(lines(if (musl) env.concat(env_bash).drop_if(|line| line.starts_with("LIBDIR")).concat(env_musl) else env.concat(env_bash)), "steps/env"),
	].concat(packed(i).keep_if(|name| !pkgs.keep_if(|pkg| name.starts_with(pkg)).is_empty()).map(earlier))
}

## What a step's `configure` is told in place of a test whose answer depends
## on the host. gnulib makes directories until their path is twice as long as
## `PATH_MAX`, to see what `getcwd` does then. Where AppArmor confines the
## process, `mkdir` fails before that, and the program gets another `getcwd`.
## live-bootstrap sets the answer for `tar-1.34` and `coreutils-9.4`, and not
## for every step that asks.
answers : Str -> List(Str)
answers = |pkg| if (["bison-3.8.2", "gettext-0.26"].contains(pkg)) ["export gl_cv_func_getcwd_path_max=\"no, but it is partly working\""] else []

## As `script-generator` starts a script for Bash.
prelude =
	\\set -e
	\\cd /steps
	\\. ./bootstrap.cfg
	\\. ./env
	\\. ./helpers.sh
	\\mkdir -p /external/repo
	\\# A package has files in `/usr/sbin` and the like, which `merged_usr` made
	\\# links. A layer has them where the links lead, as `tar` leaves them in `/`.
	\\layer() {
	\\    mkdir -p /tmp/out/root/usr/bin /tmp/out/root/usr/lib
	\\    cd /tmp/out/root
	\\    ln -s bin usr/sbin
	\\    ln -s usr/bin bin
	\\    ln -s usr/lib lib
	\\    ln -s usr/sbin sbin
	\\    "$@"
	\\    cd /tmp/out/root
	\\    rm usr/sbin bin lib sbin
	\\}
	\\

run : Step, U64 -> List(Build(Build.Built))
run = |step, i| match step {
	Kaem({ pkg, installs }) => [
		Build.task(
			"//steps:${pkg}",
			pkg,
			Run({
				toolchain: Build.inputs_as_root,
				argv: ["/usr/bin/kaem", "--verbose", "--strict", "--file", "/steps/run.kaem"],
				env: [],
				inputs: layers(i)
					.concat(Distfiles.of(pkg))
					.concat([
						LiveBootstrap.file("steps/${pkg}", "steps/${pkg}"),
						# As `script-generator` starts a step, and then what the step installed.
						Build.text(
							lines(
								["set -ex", "cd /steps"].concat(config).concat(env).concat(["pkg=${pkg}", "cd \${pkg}", "kaem --file pass1.kaem", "cd ..", "mkdir -p /tmp/out/root/usr/bin"])
									.concat(installs.map(|name| "cp /usr/bin/${name} /tmp/out/root/usr/bin/${name}\nchmod 755 /tmp/out/root/usr/bin/${name}")),
							),
							"steps/run.kaem",
						),
					]),
				outputs: [Build.tree("root", "")],
			}),
		),
	]
	MergedUsr => [
		Build.task(
			"//steps:merged-usr",
			"merged-usr",
			Run({
				toolchain: Build.inputs_as_root,
				argv: ["/usr/bin/kaem", "--verbose", "--strict", "--file", "/links.kaem"],
				env: [{ name: "PATH", value: "/usr/bin" }],
				inputs: layers(i).concat([Build.text("mkdir -p /tmp/out/root/usr\nln -s bin /tmp/out/root/usr/sbin\nln -s usr/bin /tmp/out/root/bin\nln -s usr/lib /tmp/out/root/lib\nln -s usr/sbin /tmp/out/root/sbin\n", "links.kaem")]),
				outputs: [Build.tree("root", "")],
			}),
		),
	]
	MuslTarget => []
	Build(pkg) => {
		tarball = "${pkg}_${revision(pkg, i).to_str()}"
		[
			Build.task(
				"//steps:${tarball}",
				tarball,
				Run({
					toolchain: Build.inputs_as_root,
					argv: ["/usr/bin/bash", "/steps/run.sh", pkg, "pass${pass(pkg, i).to_str()}.sh", tarball],
					env: [],
					inputs: layers(i)
						.concat(Distfiles.of(pkg))
						.concat(helpers(i, [pkg], |name| Build.text("", "external/repo/${name}.tar.bz2")))
						.concat([
							LiveBootstrap.file("steps/${pkg}", "steps/${pkg}"),
							# The package is the layer.
							Build.text(
								Str.concat(
									Str.concat(prelude, lines(answers(pkg))),
									\\build "$1" "$2"
									\\cp "/external/repo/$3.tar.bz2" /tmp/out/package.tar.bz2
									\\unpack() { bzip2 -dc /tmp/out/package.tar.bz2 | tar -xpf -; }
									\\layer unpack
									\\
								),
								"steps/run.sh",
							),
						]),
					outputs: [Build.tree("root", ""), Build.output("package.tar.bz2", "package.tar.bz2")],
				}),
			),
		]
	}
	Uninstall(pkgs) => [
		Build.task(
			"//steps:uninstall-${pkgs.first() ?? ""}",
			"uninstall-${pkgs.first() ?? ""}",
			Run({
				toolchain: Build.inputs_as_root,
				argv: ["/usr/bin/bash", "/steps/run.sh"].concat(pkgs),
				env: [],
				inputs: layers(i)
					.concat(helpers(i, pkgs, |name| Build.artifact({ producer: "//steps:${name}" }, "package.tar.bz2", "external/repo/${name}.tar.bz2")))
					.concat([
						# `uninstall` leaves a file that a later package wrote again, and
						# a link that still leads somewhere. So the layer takes away each
						# path of the packed that is gone after it.
						Build.text(
							Str.concat(
								prelude,
								\\uninstall "$@"
								\\gone() {
								\\    for pkg in "$@"; do
								\\        get_revision "$pkg"
								\\        mkdir /tmp/files
								\\        cd /tmp/files
								\\        bzip2 -dc "/external/repo/\${pkg}_$((revision-1)).tar.bz2" | tar -xf -
								\\        if command -v find >/dev/null 2>&1; then find . >/tmp/list; else get_files . >/tmp/list; fi
								\\        while IFS= read -r file; do
								\\            directory=$(dirname "$file")
								\\            if [ -d "/$directory" ] && ! [ -e "/$file" ] && ! [ -h "/$file" ]; then
								\\                mkdir -p "/tmp/out/root/$directory"
								\\                : >"/tmp/out/root/$directory/.wh.$(basename "$file")"
								\\            fi
								\\        done </tmp/list
								\\        cd /
								\\        rm -rf /tmp/files
								\\    done
								\\}
								\\layer gone "$@"
								\\
							),
							"steps/run.sh",
						),
					]),
				outputs: [Build.tree("root", "")],
			}),
		),
	]
	Fhs => [
		Build.task(
			"//steps:fhs",
			"fhs",
			Run({
				toolchain: Build.inputs_as_root,
				argv: ["/usr/bin/bash", "/steps/run.sh"],
				env: [],
				inputs: layers(i)
					.concat(helpers(i, [], |name| Build.text("", "external/repo/${name}.tar.bz2")))
					.concat([
						LiveBootstrap.file("steps/improve/finalize_fhs.sh", "steps/improve/finalize_fhs.sh"),
						# The script mounts what `mount` does not list, which no action can.
						Build.text(
							Str.concat(
								prelude,
								\\mount() { echo /dev /proc /sys /tmp /dev/shm; }
								\\. improve/finalize_fhs.sh
								\\mkdir -p /tmp/out/root/etc
								\\cp /etc/passwd /etc/group /etc/resolv.conf /etc/resolv.conf.head /tmp/out/root/etc
								\\cd /tmp/out/root
								\\mkdir -p run var/log var/lock var/spool var/tmp var/cache
								\\
							),
							"steps/run.sh",
						),
					]),
				outputs: [Build.tree("root", "")],
			}),
		),
	]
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
	"JOBS=8",
	"SWAP_SIZE=0",
	"FINAL_JOBS=8",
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
