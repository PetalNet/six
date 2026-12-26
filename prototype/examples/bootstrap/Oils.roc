import Steps
import pf.Build

## [Oils](https://oils.pub) 0.38.0, whose release is C++11 that needs no more
## than a compiler and a shell. The root of its action is what live-bootstrap's
## steps left, so the compiler is the GCC 10.5.0 that they built.
Oils := [].{
	builds : List(Build(Build.Built))
	builds = [source, Oils.shell, Oils.checked]

	## `oils-for-unix`, which is `osh` and `ysh`. It is linked with musl and
	## needs no other file.
	shell : Build(Build.Built)
	shell = Build.task(
		"//oils:oils-for-unix",
		"oils",
		Run({
			toolchain: Build.inputs_as_root,
			argv: ["/usr/bin/bash", "/build.sh"],
			env: [{ name: "PATH", value: "/usr/bin" }],
			inputs: Steps.root.concat([
				Build.artifact({ producer: "//oils:source" }, "source", "oils-for-unix-0.38.0.tar.gz"),
				Build.text(
					\\set -ex
					\\cd /tmp
					\\tar --no-same-owner -xzf /oils-for-unix-0.38.0.tar.gz
					\\cd oils-for-unix-0.38.0
					\\./configure --without-readline --cxx-for-configure g++
					\\LDFLAGS=-static _build/oils.sh --cxx g++
					\\cp _bin/g++-opt-sh/oils-for-unix /tmp/out/oils-for-unix
					\\
					,
					"build.sh",
				),
			]),
			outputs: [Build.output("oils-for-unix", "oils-for-unix")],
		}),
	)

	## Runs both shells where the action has nothing but the program.
	checked : Build(Build.Built)
	checked = Build.task(
		"//oils:checked",
		"oils",
		Capture({
			toolchain: Build.inputs_as_root,
			argv: ["/bin/osh", "-c", "echo \"osh $OILS_VERSION, from a seed of 181 bytes\"\n/bin/ysh -c 'var steps = 6 * 7; echo \"ysh counts to $steps\"'\n"],
			env: [{ name: "HOME", value: "/tmp" }],
			inputs: [
				Build.artifact({ producer: "//oils:oils-for-unix" }, "oils-for-unix", "bin/osh"),
				Build.artifact({ producer: "//oils:oils-for-unix" }, "oils-for-unix", "bin/ysh"),
			],
			output: "checked",
		}),
	)
}

source : Build(Build.Built)
source = Build.fetch({
	name: "//oils:source",
	group: "source",
	url: "https://oils.pub/download/oils-for-unix-0.38.0.tar.gz",
	digest: Sha256("a33453722819b55ee552bfd7f3c2bab8f1940def55d5c8b46af16ce95bdf8803"),
	unpack: File,
})
