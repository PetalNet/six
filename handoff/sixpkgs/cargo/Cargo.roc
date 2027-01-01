import pf.Build
import Rust
import Tools

# Builds and checks a Cargo workspace. Cargo decides what to compile; each
# crate, build script and test program then runs as its own step.
Cargo := [].{
	# A check, the name its steps carry, the package it covers and, for tests,
	# how many run at once.
	Check : [Format(Str, Str), Clippy(Str, Str), Test(Str, Str, U64), Coverage(Str, Str, U64)]

	# `library` is the Cargo library program: a file in the project or the output
	# of a step. `sources` are the project's files and directories that Cargo and
	# the compiler read, besides Cargo.toml and Cargo.lock at its root. `flags` go
	# to every Cargo command.
	Workspace : { arch : Str, library : Str, sources : List(Str), flags : List(Str), checks : List(Check) }

	mounted : Rust.Mount -> Str
	mounted = |m| Build.input(m.step, m.output, m.path)

	workspace! : Workspace => {}
	workspace! = |w| {
		for pin in Rust.pins(w.arch) {
			Build.fetch!(pin.name, pin.url, pin.sha256, pin.format, pin.strip)
		}
		scripts = [
			("ar", Tools.ar),
			("cc", Tools.cc),
			("env.jq", Tools.env_jq),
			("lcov", Tools.lcov),
			("metadata.jq", Tools.metadata_jq),
			("record", Tools.record),
			("run-script", Tools.run_script),
			("rustc", Tools.rustc),
			("skeleton", Tools.skeleton),
			("units.jq", Tools.units_jq),
			("vendor", Tools.vendor),
			("with-scripts", Tools.with_scripts),
		]
		for (name, body) in scripts {
			content = body.replace_each("@ARCH@", w.arch).replace_each("@GLIBC@", Rust.glibc)
			Build.task!("cargo:tool:${name}", "{\"text\":{\"bytes\":${Build.quote(content)},\"executable\":true}}")
		}
		# A test that asks for this machine by name gets an answer without a network.
		Build.task!("cargo:hosts", "{\"text\":{\"bytes\":\"127.0.0.1 localhost\\n::1 localhost\\n\"}}")
		sources = ["Cargo.toml", "Cargo.lock"].concat(w.sources)
		var $files = Rust.shell.map(mounted).append(Build.input("cargo:tool:skeleton", "source", "/tools/skeleton"))
		for path in sources {
			_ = Build.source!(path)
			$files = $files.append(Build.input("source:${path}", "source", "in/${path}"))
		}
		# Cargo plans from the names of the files, so an edit to one asks it nothing.
		Build.action!("cargo:skeleton", ["/bin/sh", "/tools/skeleton", "in", "/out/skeleton"], $files, { output: "tree", root: Work, env: [("PATH", "/bin")], result: Tree("out/skeleton") })

		var $graphs = []
		for check in w.checks {
			graph = match check {
				Format(_, _) => ""
				Clippy(_, member) => Str.join_with(["all-${member}", "build", "--all-targets", "-p", member], "\u(1f)")
				Test(_, member, _) => Str.join_with(["test-${member}", "test", "--no-run", "--tests", "-p", member], "\u(1f)")
				Coverage(_, member, _) => Str.join_with(["test-${member}", "test", "--no-run", "--tests", "-p", member], "\u(1f)")
			}
			if graph != "" and !$graphs.contains(graph) {
				$graphs = $graphs.append(graph)
			}
		}
		Build.choose!(w.library, Str.join_with(["lock", w.arch, Str.join_with(w.flags, "\u(1f)")].concat($graphs), "\n"), ["Cargo.lock"])

		answer = |file| Build.produced("cargo:plan", "plan/${file}")
		listed = Str.join_with(sources, "\u(1f)")
		for check in w.checks {
			match check {
				Format(job, member) => Build.choose!(w.library, Str.join_with(["format", w.arch, job, member, listed], "\n"), [answer("packages.tsv")])
				Clippy(job, member) => Build.choose!(w.library, Str.join_with(["clippy", w.arch, job, member, listed], "\n"), [answer("packages.tsv"), answer("cfg"), answer("all-${member}.tsv")])
				Test(job, member, threads) => Build.choose!(w.library, Str.join_with(["test", w.arch, job, member, listed, threads.to_str()], "\n"), [answer("packages.tsv"), answer("cfg"), answer("test-${member}.tsv")])
				Coverage(job, member, threads) => Build.choose!(w.library, Str.join_with(["coverage", w.arch, job, member, listed, threads.to_str()], "\n"), [answer("packages.tsv"), answer("cfg"), answer("test-${member}.tsv")])
			}
		}
	}
}
