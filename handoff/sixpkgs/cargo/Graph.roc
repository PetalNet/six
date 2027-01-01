import Rust
import Text

# Turns what Cargo says it would compile into steps: one for each crate, build
# script run, test program and check. Cargo's answer arrives as the lines that
# tools/metadata.jq and tools/units.jq write.
Graph := [].{
	# `library` says whether the package has a library target.
	Package : { id : Str, name : Str, version : Str, dir : Str, registry : Bool, member : Bool, links : Str, features : List(Str), library : Bool, about : List(Str) }
	Dep : { index : U64, name : Str, noprelude : Bool }
	Unit : { pkg : Str, kind : Str, types : List(Str), name : Str, src : Str, edition : Str, mode : Str, features : List(Str), opt : Str, debuginfo : Str, assertions : Str, overflow : Str, panic : Str, lto : Str, units : Str, strip : Str, profile : Str, rpath : Str, split : Str, deps : List(Dep), line : Str }
	Target : { pkg : Str, kind : Str, name : Str, src : Str, edition : Str }

	# What Cargo says about the project besides its units. `plain` lists the
	# tests that bring their own `main`, `flags` what Cargo's configuration adds
	# to every compiler command, and `env` the variables it sets, already quoted.
	Project : { crates : Dict(Str, Package), local : List(Str), entries : List(Target), lints : Dict(Str, List(Str)), plain : List(Str), flags : List(Str), env : List((Str, Str)) }

	# What one request to the library fixes for every step it gives. `lto` says
	# for each unit what its compiler leaves for a link that optimizes again.
	Context : { arch : Str, coverage : Bool, sources : List(Str), project : Project, units : List(Unit), lto : List(Str), cfg : List((Str, Str)) }

	# For each unit: its identity, the name of its step and the file that step
	# makes. A unit without a step has an empty name.
	State : { idents : List(Str), names : List(Str), files : List(Str), done : List(Bool), lines : List(Str) }

	no_package : Package
	no_package = { id: "", name: "", version: "", dir: "", registry: Bool.False, member: Bool.False, links: "", features: [], library: Bool.False, about: [] }

	no_unit : Unit
	no_unit = { pkg: "", kind: "", types: [], name: "", src: "", edition: "", mode: "", features: [], opt: "", debuginfo: "", assertions: "", overflow: "", panic: "", lto: "", units: "", strip: "", profile: "", rpath: "", split: "", deps: [], line: "" }

	csv : Str -> List(Str)
	csv = |text| if text == "" [] else text.split_on(",")

	parse_packages : Str -> Project
	parse_packages = |text| {
		var $crates = Dict.empty()
		var $local = []
		var $entries = []
		var $lints = Dict.empty()
		var $plain = []
		var $flags = []
		var $env = []
		for line in text.split_on("\n") {
			f = line.split_on("\t")
			at = |n| f.get(n) ?? ""
			if at(0) == "P" {
				registry = at(5) == "registry"
				$crates = $crates.insert(at(1), { id: at(1), name: at(2), version: at(3), dir: at(4), registry, member: at(6) == "member", links: at(7), features: csv(at(8)), library: at(9) == "library", about: f.drop_first(10) })
				if !registry {
					$local = $local.append(at(4))
				}
			} else if at(0) == "T" {
				$entries = $entries.append({ pkg: at(1), kind: at(2), name: at(3), src: at(4), edition: at(5) })
			} else if at(0) == "L" {
				$lints = $lints.insert(at(1), f.drop_first(2))
			} else if at(0) == "H" {
				$plain = $plain.append(at(1))
			} else if at(0) == "F" {
				$flags = linker_flags(f.drop_first(1).keep_if(|flag| flag != ""))
			} else if at(0) == "E" {
				$env = $env.append((at(1), at(2)))
			}
		}
		{ crates: $crates, local: $local, entries: $entries, lints: $lints, plain: $plain, flags: $flags, env: $env }
	}

	# The linker runs without a C compiler in front, so an argument that Cargo's
	# configuration addresses to one is taken apart, as `with-scripts` does for
	# those of a build script.
	linker_flags : List(Str) -> List(Str)
	linker_flags = |flags| {
		var $out = []
		var $option = Bool.False
		for flag in flags {
			if !$option and flag == "-C" {
				$option = Bool.True
			} else {
				value = if $option flag else if flag.starts_with("-Clink-arg=") flag.drop_prefix("-C") else ""
				if value.starts_with("link-arg=-Wl,") {
					for part in value.drop_prefix("link-arg=-Wl,").split_on(",") {
						$out = $out.concat(["-C", "link-arg=${part}"])
					}
				} else if $option {
					$out = $out.concat(["-C", flag])
				} else {
					$out = $out.append(flag)
				}
				$option = Bool.False
			}
		}
		if $option $out.append("-C") else $out
	}

	parse_units : Str -> { units : List(Unit), roots : List(U64) }
	parse_units = |text| {
		var $units = []
		var $roots = []
		for line in text.split_on("\n") {
			f = line.split_on("\t")
			at = |n| f.get(n) ?? ""
			if at(0) == "U" {
				# What a build script hears of the profile. Cargo's graph does not say
				# which of the two a profile with another name was made from.
				profile = if at(18) == "dev" or at(18) == "test" "debug" else "release"
				deps = csv(at(21)).map(
					|dep| {
						parts = dep.split_on(":")
						{ index: U64.from_str(parts.get(0) ?? "") ?? 0, name: parts.get(1) ?? "", noprelude: (parts.get(2) ?? "") == "true" }
					},
				)
				$units = $units.append({ pkg: at(1), kind: at(2), types: csv(at(3)), name: at(4), src: at(5), edition: at(6), mode: at(7), features: csv(at(9)), opt: at(10), debuginfo: at(11), assertions: at(12), overflow: at(13), panic: at(14), lto: at(15), units: at(16), strip: at(17), profile, rpath: at(19), split: at(20), deps, line: Str.join_with(f.take_first(18).concat([profile, at(19), at(20)]), "\t") })
			} else if at(0) == "R" {
				$roots = f.drop_first(1).map(|n| U64.from_str(n) ?? 0)
			}
		}
		{ units: $units, roots: $roots }
	}

	# What `rustc --print cfg` says about the target, as the variables Cargo
	# gives build scripts: a name's values with commas between them, and nothing
	# for a name that stands alone.
	parse_cfg : Str -> List((Str, Str))
	parse_cfg = |text| {
		var $names = []
		var $values = []
		for line in text.split_on("\n") {
			# Cargo takes this one from the profile, not from the compiler.
			if line != "" and line != "debug_assertions" {
				(name, found) = match line.split_first("=") {
					Ok({ before, after }) => (before, [after.drop_prefix("\"").drop_suffix("\"")])
					Err(_) => (line, [])
				}
				match $names.find_first_index(|n| n == name) {
					Ok(i) => {
						$values = $values.set(i, ($values.get(i) ?? []).concat(found)) ?? $values
					}
					Err(_) => {
						$names = $names.append(name)
						$values = $values.append(found)
					}
				}
			}
		}
		List.map2($names, $values, |name, found| ("CARGO_CFG_${Text.variable(name)}", Text.quote(Str.join_with(found, ","))))
	}

	unit : Context, U64 -> Unit
	unit = |ctx, i| ctx.units.get(i) ?? no_unit

	owner : Context, Str -> Package
	owner = |ctx, id| ctx.project.crates.get(id) ?? no_package

	mount : Rust.Mount -> Str
	mount = |m| input(m.step, m.output, m.path)

	input : Str, Str, Str -> Str
	input = |step, output, path| "{\"key\":${Text.quote("@${step}")},\"output\":${Text.quote(output)},\"path\":${Text.quote(path)}}"

	tool : Str -> Str
	tool = |name| input("cargo:tool:${name}", "source", "/tools/${name}")

	Run : { name : Str, argv : List(Str), env : List((Str, Str)), inputs : List(Str), output : Str, capture : Bool, tree : Str }

	# One step that runs a program. `env` holds values that are already quoted.
	run : Run -> Str
	run = |r| {
		sorted = r.env.sort_with(|(a, _), (b, _)| Text.compare(a, b))
		var $env = []
		var $last = ""
		for (name, value) in sorted {
			if name != $last {
				$env = $env.append("{\"name\":${Text.quote(name)},\"value\":${value}}")
			}
			$last = name
		}
		tree = if r.tree == "" "" else ",\"tree\":${Text.quote(r.tree)}"
		capture = if r.capture "true" else "false"
		"${r.name}\t{\"run\":{\"argv\":[${Str.join_with(r.argv.map(Text.quote), ",")}],\"env\":[${Str.join_with($env, ",")}],\"inputs\":[${Str.join_with(r.inputs, ",")}],\"output\":${Text.quote(r.output)},\"capture\":${capture},\"root\":\"work\"${tree}}}"
	}

	literal : Str, Str -> Str
	literal = |name, content| "${name}\t{\"text\":{\"bytes\":${Text.quote(content)}}}"

	# The program a step runs on a package's files.
	Reader : [Compiling, Formatting, Linting]

	# The project's files that a package of the workspace is compiled from, at the
	# paths Cargo saw: its own, without the packages nested in its directory, and
	# every file outside it that is no other package's code and lies beside or
	# above it, such as the settings of rustfmt and Clippy at the root or a file
	# that several packages include. A file in the directory of a package beside
	# it is out of its reach. The settings of rustfmt and of Clippy go only to
	# the step that runs that program, and the lock file, the workspace's manifest
	# and Cargo's configuration to none, so an edit to them compiles nothing.
	package_inputs : Context, Package, Reader -> List(Str)
	package_inputs = |ctx, p, reader| {
		if p.registry {
			return [input("cargo:crate:${p.name}-${p.version}", "source", p.dir)]
		}
		inside = |path, dir| dir == "/src" or path == dir or path.starts_with("${dir}/")
		local = ctx.project.local
		ctx.sources
			.keep_if(
				|source| {
					path = "/src/${source}"
					# Every package whose directory holds the file holds this package too.
					near = !local.any(|other| inside(path, other) and !inside(p.dir, other))
					code = local.any(|other| inside(other, path)) or ctx.project.entries.any(|entry| inside(entry.src, path))
					file = source.split_on("/").last() ?? ""
					unread = (reader != Formatting and (file == "rustfmt.toml" or file == ".rustfmt.toml")) or (reader != Linting and (file == "clippy.toml" or file == ".clippy.toml"))
					# Cargo alone reads these, when it plans.
					planning = source == "Cargo.lock" or (source == "Cargo.toml" and p.dir != "/src") or source == ".cargo" or source.starts_with(".cargo/")
					!unread and !planning and (inside(p.dir, path) or (near and (inside(path, p.dir) or !code)))
				},
			)
			.map(|source| input("source:${source}", "source", "/src/${source}"))
	}

	package_env : Package -> List((Str, Str))
	package_env = |p| {
		# 1.2.3-pre+build: what follows the plus sign may hold a hyphen of its own.
		plain = p.version.split_on("+").first() ?? ""
		(numbers, pre) = match plain.split_first("-") {
			Ok({ before, after }) => (before, after)
			Err(_) => (plain, "")
		}
		parts = numbers.split_on(".")
		about = |n| p.about.get(n) ?? "\"\""
		[
			("CARGO", "\"/bin/cargo\""),
			("CARGO_HOME", "\"/tmp/cargo\""),
			("CARGO_MANIFEST_DIR", Text.quote(p.dir)),
			("CARGO_MANIFEST_PATH", Text.quote("${p.dir}/Cargo.toml")),
			("CARGO_PKG_AUTHORS", about(0)),
			("CARGO_PKG_DESCRIPTION", about(1)),
			("CARGO_PKG_HOMEPAGE", about(2)),
			("CARGO_PKG_REPOSITORY", about(3)),
			("CARGO_PKG_LICENSE", about(4)),
			("CARGO_PKG_LICENSE_FILE", about(5)),
			("CARGO_PKG_RUST_VERSION", about(6)),
			("CARGO_PKG_README", about(7)),
			("CARGO_PKG_NAME", Text.quote(p.name)),
			("CARGO_PKG_VERSION", Text.quote(p.version)),
			("CARGO_PKG_VERSION_MAJOR", Text.quote(parts.get(0) ?? "")),
			("CARGO_PKG_VERSION_MINOR", Text.quote(parts.get(1) ?? "")),
			("CARGO_PKG_VERSION_PATCH", Text.quote(parts.get(2) ?? "")),
			("CARGO_PKG_VERSION_PRE", Text.quote(pre)),
			("LD_LIBRARY_PATH", Text.quote(Rust.library_path)),
		]
	}

	# Whether the unit reports the lines it ran: the workspace's own code, when
	# coverage is asked for.
	instrumented : Context, Unit -> Bool
	instrumented = |ctx, u| ctx.coverage and owner(ctx, u.pkg).member and (u.mode == "test" or (u.mode == "build" and u.kind != "custom-build" and u.kind != "proc-macro"))

	# Gives every unit that `i` needs, and `i`, a name that changes with anything
	# that changes what it compiles. A crate keeps its name when Cargo numbers the
	# units differently, so the same crate is the same step in every graph.
	identify : Context, List(Str), U64 -> List(Str)
	identify = |ctx, idents, i| {
		if (idents.get(i) ?? "?") != "" {
			return idents
		}
		u = unit(ctx, i)
		var $idents = idents
		var $deps = []
		for d in u.deps {
			$idents = identify(ctx, $idents, d.index)
			$deps = $deps.append("${d.name}=${$idents.get(d.index) ?? ""}:${if d.noprelude "noprelude" else ""}")
		}
		described = [Rust.version, Rust.glibc, ctx.arch, if instrumented(ctx, u) "coverage" else "", ctx.lto.get(i) ?? "", u.line].concat($deps.sort_with(Text.compare))
		short = Str.from_utf8_lossy(Text.digest(Str.join_with(described, "\n")).to_utf8().take_first(16))
		$idents.set(i, short) ?? $idents
	}

	# Marks every unit whose output the compiler of `i` has to find. It looks
	# through libraries, and stops at build scripts and macros, which have run or
	# been loaded by then.
	reach : Context, List(Bool), U64 -> List(Bool)
	reach = |ctx, seen, i| {
		var $seen = seen
		for d in unit(ctx, i).deps {
			if !($seen.get(d.index) ?? Bool.True) {
				$seen = $seen.set(d.index, Bool.True) ?? $seen
				dep = unit(ctx, d.index)
				if dep.mode != "run-custom-build" and dep.kind != "proc-macro" {
					$seen = reach(ctx, $seen, d.index)
				}
			}
		}
		$seen
	}

	label : Context, State, U64 -> Str
	label = |ctx, state, i| {
		u = unit(ctx, i)
		p = owner(ctx, u.pkg)
		"${p.name}@${p.version}:${u.kind}:${u.name}:${u.mode}:${state.idents.get(i) ?? ""}"
	}

	# The unit that runs the build script of this unit's package, if it has one.
	own_script : Context, Unit -> Try(U64, [None])
	own_script = |ctx, u| {
		if u.kind == "custom-build" {
			return Err(None)
		}
		for d in u.deps {
			dep = unit(ctx, d.index)
			if dep.mode == "run-custom-build" and dep.pkg == u.pkg {
				return Ok(d.index)
			}
		}
		Err(None)
	}

	Compiler : [Rustc, Clippy]

	# Cargo compiles build scripts and macros for the machine that builds.
	for_host : Unit -> Bool
	for_host = |u| u.kind == "custom-build" or u.kind == "proc-macro"

	can_lto : Str -> Bool
	can_lto = |t| t == "bin" or t == "staticlib" or t == "cdylib"

	needs_object : List(Str) -> Bool
	needs_object = |types| types.any(|t| can_lto(t) or t == "dylib" or t == "proc-macro")

	when_needed : List(Str) -> Str
	when_needed = |types| if types.all(|t| t == "dylib") "object" else "both"

	# What each unit's compiler leaves for a link that optimizes the whole
	# program again, by Cargo's rules: machine code ("object"), the compiler's
	# own form of the code ("bitcode"), "both", neither because the profile turns
	# the optimization "off", or "run:" and the kind it performs itself. A crate
	# follows the programs that are linked from it.
	lto_modes : List(Unit), List(U64) -> List(Str)
	lto_modes = |units, roots| {
		var $modes = units.map(|_| "")
		for root in roots {
			u = units.get(root) ?? no_unit
			start = if u.lto == "false" {
				"object"
			} else if u.lto == "off" {
				"off"
			} else if for_host(u) {
				"object"
			} else if needs_object(u.types) {
				when_needed(u.types)
			} else {
				"bitcode"
			}
			$modes = spread(units, $modes, root, start)
		}
		$modes
	}

	spread : List(Unit), List(Str), U64, Str -> List(Str)
	spread = |units, modes, i, parent| {
		u = units.get(i) ?? no_unit
		types = if u.mode == "test" or u.mode == "doctest" ["bin"] else u.types
		running = parent.starts_with("run:")
		needs = needs_object(types)
		found = if for_host(u) {
			"object"
		} else if types.all(can_lto) {
			if u.lto == "off" "off" else if u.lto == "false" "object" else if u.lto == "true" "run:" else "run:${u.lto}"
		} else if running and !needs {
			"bitcode"
		} else if (running or parent == "bitcode") and needs {
			when_needed(types)
		} else {
			parent
		}
		before = modes.get(i) ?? ""
		# A crate that two programs need differently serves both.
		merged = if before == "" or found == before {
			found
		} else if found.starts_with("run:") {
			found
		} else if before.starts_with("run:") {
			before
		} else if found == "off" or before == "off" {
			"off"
		} else {
			"both"
		}
		if merged == before {
			return modes
		}
		var $modes = modes.set(i, merged) ?? modes
		for d in u.deps {
			$modes = spread(units, $modes, d.index, merged)
		}
		$modes
	}

	# The profile's settings as compiler flags, in Cargo's words.
	profile_flags : Context, U64 -> List(Str)
	profile_flags = |ctx, i| {
		u = unit(ctx, i)
		optimized = u.opt != "0"
		asserts = u.assertions == "true"
		overflow = u.overflow == "true"
		debug = u.debuginfo != "0" and u.debuginfo != "none"
		strip = u.strip.with_ascii_lowercased()
		mode = ctx.lto.get(i) ?? ""
		[
			if optimized ["-C", "opt-level=${u.opt}"] else [],
			if u.panic != "unwind" ["-C", "panic=${u.panic}"] else [],
			if mode == "run:" {
				["-C", "lto"]
			} else if mode.starts_with("run:") {
				["-C", "lto=${mode.drop_prefix("run:")}"]
			} else if mode == "off" {
				["-C", "lto=off", "-C", "embed-bitcode=no"]
			} else if mode == "bitcode" {
				["-C", "linker-plugin-lto"]
			} else if mode == "object" {
				["-C", "embed-bitcode=no"]
			} else {
				[]
			},
			if u.units != "" ["-C", "codegen-units=${u.units}"] else [],
			if debug ["-C", "debuginfo=${u.debuginfo}"] else [],
			if debug and u.split != "" ["-C", "split-debuginfo=${u.split}"] else [],
			# The compiler takes one of these two from the other unless told.
			if optimized and asserts {
				["-C", "debug-assertions=on"].concat(if overflow [] else ["-C", "overflow-checks=off"])
			} else if optimized {
				if overflow ["-C", "overflow-checks=on"] else []
			} else if asserts {
				if overflow [] else ["-C", "overflow-checks=off"]
			} else {
				["-C", "debug-assertions=off"].concat(if overflow ["-C", "overflow-checks=on"] else [])
			},
			if u.rpath == "true" ["-C", "rpath"] else [],
			if strip != "" and strip != "none" ["-C", "strip=${strip}"] else [],
			if instrumented(ctx, u) ["-C", "instrument-coverage", "--cfg", "coverage"] else [],
		].join()
	}

	# The programs of its own package that a test or benchmark can start: each
	# one's name, its unit and where the step finds it.
	programs : Context, U64 -> List((Str, U64, Str))
	programs = |ctx, i| {
		u = unit(ctx, i)
		if u.kind != "test" and u.kind != "bench" {
			return []
		}
		u.deps
			.keep_if(
				|d| {
					dep = unit(ctx, d.index)
					dep.kind == "bin" and dep.mode == "build" and dep.pkg == u.pkg
				},
			)
			.map(|d| (unit(ctx, d.index).name, d.index, "/exe/${unit(ctx, d.index).name}"))
	}

	# Adds the variables of Cargo's configuration that the step does not set itself.
	configured : Context, List((Str, Str)) -> List((Str, Str))
	configured = |ctx, env| env.concat(ctx.project.env.keep_if(|(name, _)| !env.any(|(set, _)| set == name)))

	# The compiler's command for a unit, with what it reads. Clippy gets the same
	# command as rustc and writes only the crate's metadata.
	command : Context, State, U64, Compiler -> Run
	command = |ctx, state, i, compiler| {
		u = unit(ctx, i)
		p = owner(ctx, u.pkg)
		id = state.idents.get(i) ?? ""
		crate = u.name.replace_each("-", "_")
		test = u.mode == "test"
		executable = test or u.types.contains("bin")
		linked = compiler == Rustc and (test or u.types.any(|t| t != "lib" and t != "rlib"))
		file = state.files.get(i) ?? ""
		# A library of several kinds leaves a directory with one file for each.
		tree = compiler == Rustc and file.starts_with("built/")
		output = if compiler == Clippy "lib${crate}-${id}.rmeta" else if tree "built" else file
		kind = if !test {
			u.types.join_map(|t| ["--crate-type", t])
		} else if ctx.project.plain.contains(u.src) {
			# A test that brings its own `main` is a program like any other.
			["--cfg", "test"]
		} else {
			["--test"]
		}
		host = if u.kind == "proc-macro" ["--extern", "proc_macro", "-C", "prefer-dynamic"] else []
		emitted = if compiler == Clippy {
			["--emit=metadata", "-o", "/tmp/out/${output}"]
		} else if tree {
			["--emit=link", "--out-dir", "/built", "-C", "extra-filename=-${id}"]
		} else {
			["--emit=link", "-o", "/tmp/out/${output}"]
		}
		declared = Str.join_with(p.features.map(|f| "\"${f}\""), ", ")
		lints = if p.registry {
			# Like Cargo, do not let a dependency's warnings fail or clutter the build.
			["--cap-lints", "allow"]
		} else {
			(ctx.project.lints.get(p.dir) ?? []).concat(if compiler == Clippy and p.member ["-D", "warnings"] else [])
		}
		program = if compiler == Clippy "/bin/clippy-driver" else "/rust/bin/rustc"
		# The compiler runs where Cargo runs it: at the project's root for a
		# package in the project, so the paths it reports and records start
		# there, and in its own directory for a downloaded crate.
		source = if p.registry u.src else u.src.drop_prefix("/src/")
		start = [program, "--sysroot", "/std", "--crate-name", crate, "--edition=${u.edition}", source]
			.concat(kind)
			.concat(host)
			.concat(emitted)
			.concat(profile_flags(ctx, i))
			.concat(["--check-cfg", "cfg(docsrs,test)", "--check-cfg", "cfg(feature, values(${declared}))"])
			.concat(u.features.join_map(|f| ["--cfg", "feature=\"${f}\""]))
			.concat(["-C", "metadata=${id}"])
			.concat(lints)
			.concat(if linked Rust.link_flags(ctx.arch, executable) else [])
			.concat(["-L", "dependency=/tmp/work/deps"])
		var $env = package_env(p).append(("CARGO_CRATE_NAME", Text.quote(crate)))
		if p.member {
			$env = $env.append(("CARGO_PRIMARY_PACKAGE", "\"1\""))
		}
		if u.kind == "bin" or (u.kind == "example" and executable) {
			$env = $env.append(("CARGO_BIN_NAME", Text.quote(u.name)))
		}
		if u.kind == "test" or u.kind == "bench" {
			$env = $env.append(("CARGO_TARGET_TMPDIR", "\"/tmp\""))
		}
		var $inputs = Rust.compiler(ctx.arch).map(mount).concat(package_inputs(ctx, p, if compiler == Clippy Linting else Compiling))
		if compiler == Clippy {
			$inputs = $inputs.concat(Rust.clippy.map(mount))
		}
		if linked {
			$inputs = $inputs.concat(Rust.linking(ctx.arch).map(mount))
		}
		for (name, j, path) in programs(ctx, i) {
			$env = $env.append(("CARGO_BIN_EXE_${name}", Text.quote(path)))
			$inputs = $inputs.append(input(state.names.get(j) ?? "", state.files.get(j) ?? "", path))
		}
		var $scripts = ["dir", if p.registry p.dir else "/src"]
		own = own_script(ctx, u)
		match own {
			Ok(j) => {
				at = "/out/${state.idents.get(j) ?? ""}"
				library = u.kind != "bin" and u.kind != "test" and u.kind != "bench" and u.kind != "example"
				roles = [
					if u.kind == "bin" ["bins", "bin=${u.name}"] else [],
					if u.kind == "test" ["tests"] else [],
					if u.kind == "bench" ["benches"] else [],
					if u.kind == "example" and executable ["examples"] else [],
					if !test and u.types.contains("cdylib") ["cdylib"] else [],
					# A package's library gets the script's `-l` flags, and so does
					# every program of a package without one.
					if library or !p.library ["libs"] else [],
				].join()
				$scripts = $scripts.concat(["own", if roles.is_empty() "-" else Str.join_with(roles, ","), "${at}/output"])
				$env = $env.append(("OUT_DIR", Text.quote("${at}/out")))
				$inputs = $inputs.append(input(state.names.get(j) ?? "", "tree", at))
			}
			Err(_) => {}
		}
		seen = reach(ctx, ctx.units.map(|_| Bool.False), i)
		var $needed = []
		var $j = 0
		for found in seen {
			if found and (state.names.get($j) ?? "") != "" {
				$needed = $needed.append($j)
			}
			$j = $j + 1
		}
		for j in $needed.sort_by(|n| Text.hex(state.idents.get(n) ?? "")) {
			dep = unit(ctx, j)
			name = state.names.get(j) ?? ""
			if dep.mode == "run-custom-build" {
				if Ok(j) != own and linked {
					at = "/out/${state.idents.get(j) ?? ""}"
					$scripts = $scripts.concat(["link", "${at}/output"])
					$inputs = $inputs.append(input(name, "tree", at))
				}
			} else if !dep.types.contains("bin") {
				# A program is started, not linked: see `programs`.
				file_j = state.files.get(j) ?? ""
				$inputs = $inputs.append(input(name, file_j, "deps/${file_j.split_on("/").last() ?? ""}"))
			}
		}
		externs = u.deps
			.keep_if(
				|d| {
					dep = unit(ctx, d.index)
					dep.mode != "run-custom-build" and !dep.types.contains("bin")
				},
			)
			.map(|d| "${if d.noprelude "noprelude:" else ""}${d.name}=/tmp/work/deps/${(state.files.get(d.index) ?? "").split_on("/").last() ?? ""}")
			.sort_with(Text.compare)
			.join_map(|e| ["--extern", e])
		argv = start.concat(externs).concat(ctx.project.flags)
		{
			name: "",
			argv: ["/bin/sh", "/tools/with-scripts"].concat($scripts).append("--").concat(argv),
			env: configured(ctx, $env),
			inputs: $inputs.concat(Rust.shell.map(mount)).append(tool("with-scripts")),
			output,
			capture: Bool.False,
			tree: if tree "built" else "",
		}
	}

	# Runs a package's build script and keeps what it wrote and printed.
	script_run : Context, State, U64 -> Run
	script_run = |ctx, state, i| {
		u = unit(ctx, i)
		p = owner(ctx, u.pkg)
		at = "/out/${state.idents.get(i) ?? ""}"
		var $program = ""
		var $deps = []
		var $inputs = Rust.compiler(ctx.arch)
			.concat(Rust.linking(ctx.arch))
			.concat(Rust.shell)
			.concat(Rust.zig)
			.map(mount)
			.concat(["cc", "ar", "rustc", "run-script"].map(tool))
			.concat(package_inputs(ctx, p, Compiling))
		for d in u.deps {
			dep = unit(ctx, d.index)
			name = state.names.get(d.index) ?? ""
			if dep.mode == "run-custom-build" {
				links = owner(ctx, dep.pkg).links
				if links != "" {
					from = "/out/${state.idents.get(d.index) ?? ""}"
					$deps = $deps.append("${links.with_ascii_uppercased().replace_each("-", "_")}\t${from}/output")
					$inputs = $inputs.append(input(name, "tree", from))
				}
			} else {
				file = state.files.get(d.index) ?? ""
				$program = "/tmp/work/${file}"
				$inputs = $inputs.append(input(name, file, file))
			}
		}
		triple = Rust.triple(ctx.arch)
		flags = ["-C", "linker=/rust/lib/rustlib/${triple}/bin/rust-lld", "-C", "linker-flavor=ld.lld"].concat(ctx.project.flags)
		var $env = package_env(p).concat(ctx.cfg).concat(
			[
				("OUT_DIR", Text.quote("${at}/out")),
				("TARGET", Text.quote(triple)),
				("HOST", Text.quote(triple)),
				("NUM_JOBS", "\"4\""),
				("OPT_LEVEL", Text.quote(u.opt)),
				("PROFILE", Text.quote(u.profile)),
				("DEBUG", if u.debuginfo == "0" or u.debuginfo == "none" "\"false\"" else "\"true\""),
				("RUSTC", "\"/tools/rustc\""),
				("RUSTDOC", "\"/rust/bin/rustdoc\""),
				("CARGO_ENCODED_RUSTFLAGS", Text.quote(Str.join_with(flags, "\u(1f)"))),
				("CARGO_CFG_FEATURE", Text.quote(Str.join_with(u.features, ","))),
				("CARGO_TRIM_PATHS_REMAP", "\"\""),
				("CARGO_TRIM_PATHS_SCOPE", "\"none\""),
				("CC", "\"/tools/cc\""),
				("AR", "\"/tools/ar\""),
				("PATH", "\"/bin:/tools\""),
				("HOME", "\"/tmp\""),
				("ZIG_GLOBAL_CACHE_DIR", "\"/tmp/zig\""),
				("ZIG_LOCAL_CACHE_DIR", "\"/tmp/zig-local\""),
			],
		)
		if u.assertions == "true" {
			$env = $env.append(("CARGO_CFG_DEBUG_ASSERTIONS", "\"\""))
		}
		if p.links != "" {
			$env = $env.append(("CARGO_MANIFEST_LINKS", Text.quote(p.links)))
		}
		for feature in u.features {
			$env = $env.append(("CARGO_FEATURE_${Text.variable(feature)}", "\"1\""))
		}
		told = $deps.sort_with(Text.compare).join_map(|dep| ["dep"].concat(dep.split_on("\t")))
		# Cargo refuses a linker argument for a program the package does not have.
		bins = ctx.project.entries.keep_if(|entry| entry.pkg == p.id and entry.kind == "bin").map(|entry| entry.name).sort_with(Text.compare)
		{
			name: "script:${label(ctx, state, i)}",
			argv: ["/bin/sh", "/tools/run-script", p.dir, at, Str.join_with(bins, ",")].concat(told).concat(["--", $program]),
			env: configured(ctx, $env),
			inputs: $inputs,
			output: "tree",
			capture: Bool.False,
			tree: at.drop_prefix("/"),
		}
	}

	# Adds the steps for unit `i` after those of every unit it needs.
	emit : Context, State, U64 -> State
	emit = |ctx, state, i| {
		if state.done.get(i) ?? Bool.True {
			return state
		}
		u = unit(ctx, i)
		var $state = { ..state, done: state.done.set(i, Bool.True) ?? state.done }
		for d in u.deps {
			$state = emit(ctx, $state, d.index)
		}
		before = $state
		if u.mode == "run-custom-build" {
			step = script_run(ctx, before, i)
			{ ..before, names: before.names.set(i, step.name) ?? before.names, lines: before.lines.append(run(step)) }
		} else if u.mode == "build" or u.mode == "test" {
			id = before.idents.get(i) ?? ""
			crate = u.name.replace_each("-", "_")
			linkable = u.types.contains("lib") or u.types.contains("rlib")
			file = if u.mode == "test" or u.types.contains("bin") {
				"${crate}-${id}"
			} else if u.kind == "proc-macro" {
				"lib${crate}-${id}.so"
			} else if u.types.len() == 1 and linkable {
				"lib${crate}-${id}.rlib"
			} else if linkable {
				"built/lib${crate}-${id}.rlib"
			} else if u.types.contains("dylib") or u.types.contains("cdylib") {
				"built/lib${crate}-${id}.so"
			} else {
				"built/lib${crate}-${id}.a"
			}
			name = "rustc:${label(ctx, before, i)}"
			named = { ..before, names: before.names.set(i, name) ?? before.names, files: before.files.set(i, file) ?? before.files }
			step = command(ctx, named, i, Rustc)
			{ ..named, lines: named.lines.append(run({ ..step, name })) }
		} else {
			# A documentation test has nothing to compile ahead of its run.
			before
		}
	}

	begin : Context -> State
	begin = |ctx| {
		blank = ctx.units.map(|_| "")
		var $idents = blank
		var $i = 0
		for _ in ctx.units {
			$idents = identify(ctx, $idents, $i)
			$i = $i + 1
		}
		{ idents: $idents, names: blank, files: blank, done: ctx.units.map(|_| Bool.False), lines: [] }
	}

	# A package's directory as the report names it: from the project's root.
	relative : Str -> Str
	relative = |dir| if dir == "/src" "." else dir.drop_prefix("/src/")

	# Runs each test program of the graph in its package's directory. A step's
	# name says which check it belongs to, so one job can hold several.
	tests : Context, List(U64), Str, Str, Str -> List(Str)
	tests = |ctx, roots, job, member, threads| {
		check = if ctx.coverage "coverage" else "test"
		var $state = begin(ctx)
		# What the report reads: each test's profiles, and every program that wrote them.
		var $profiles = []
		var $objects = []
		var $dir = "."
		for root in roots {
			$state = emit(ctx, $state, root)
			u = unit(ctx, root)
			name = $state.names.get(root) ?? ""
			if u.mode == "test" and name != "" {
				p = owner(ctx, u.pkg)
				$dir = relative(p.dir)
				file = $state.files.get(root) ?? ""
				step = "${job}:${check}:${label(ctx, $state, root)}"
				var $inputs = Rust.runtime(ctx.arch)
					.concat(Rust.shell)
					.concat(Rust.certificates)
					.map(mount)
					.concat(package_inputs(ctx, p, Compiling))
					.concat([input(name, file, "test"), input("cargo:hosts", "source", "/etc/hosts"), tool("with-scripts")])
				var $env = package_env(p).concat([("HOME", "\"/tmp\""), ("PATH", "\"/bin\""), ("RUST_TEST_THREADS", Text.quote(threads))])
				if u.kind == "proc-macro" {
					# Like the compiler that loads it, a macro's test program takes Rust's own library as a shared one.
					shared = Rust.shared(ctx.arch)
					$inputs = $inputs.append(mount(shared))
					$env = $env.map(|(variable, value)| if variable == "LD_LIBRARY_PATH" (variable, Text.quote("${Rust.library_path}:${shared.path}")) else (variable, value))
				}
				var $scripts = ["dir", p.dir]
				# The program finds what its package's build script left, as under Cargo.
				match own_script(ctx, u) {
					Ok(j) => {
						at = "/out/${$state.idents.get(j) ?? ""}"
						$scripts = $scripts.concat(["env", "${at}/output"])
						$env = $env.append(("OUT_DIR", Text.quote("${at}/out")))
						$inputs = $inputs.append(input($state.names.get(j) ?? "", "tree", at))
					}
					Err(_) => {}
				}
				for (program, j, path) in programs(ctx, root) {
					$env = $env.append(("CARGO_BIN_EXE_${program}", Text.quote(path)))
					$inputs = $inputs.append(input($state.names.get(j) ?? "", $state.files.get(j) ?? "", path))
				}
				argv = ["/bin/sh", "/tools/with-scripts"].concat($scripts).concat(["--", "/tmp/work/test"])
				if ctx.coverage {
					env = configured(ctx, $env.append(("LLVM_PROFILE_FILE", "\"/cover/%m_%p.profraw\"")))
					$state = { ..$state, lines: $state.lines.append(run({ name: step, argv, env, inputs: $inputs, output: "profiles", capture: Bool.False, tree: "cover" })) }
					$profiles = $profiles.append("${file}\t${step}")
					$objects = $objects.append("${file}\t${name}")
					# A program that a test starts leaves a profile too.
					for (_, j, _) in programs(ctx, root) {
						$objects = $objects.append("${$state.files.get(j) ?? ""}\t${$state.names.get(j) ?? ""}")
					}
				} else {
					$state = { ..$state, lines: $state.lines.append(run({ name: step, argv, env: configured(ctx, $env), inputs: $inputs, output: "log", capture: Bool.True, tree: "" })) }
				}
			}
		}
		if ctx.coverage and !$profiles.is_empty() {
			report = "${member}.info"
			# Each once and in the order of their names, whatever the order Cargo listed the tests in.
			var $programs = []
			for object in $objects.sort_with(Text.compare) {
				if !$programs.contains(object) {
					$programs = $programs.append(object)
				}
			}
			part = |line, n| line.split_on("\t").get(n) ?? ""
			reports = $profiles
				.sort_with(Text.compare)
				.map(|line| input(part(line, 1), "profiles", "/profiles/${part(line, 0)}"))
				.concat($programs.map(|line| input(part(line, 1), part(line, 0), "bin/${part(line, 0)}")))
			inputs = Rust.runtime(ctx.arch)
				.concat(Rust.shell)
				.concat(Rust.llvm(ctx.arch))
				.concat([{ step: "rust:zlib1g", output: "source/usr/lib/${Rust.multiarch(ctx.arch)}", path: "/lib/z" }])
				.map(mount)
				.append(tool("lcov"))
				.concat(reports)
			lcov = run({
				name: "${job}:${report}",
				argv: ["/bin/sh", "/tools/lcov", "/tmp/out/${report}", $dir, Str.join_with(ctx.project.local.map(relative), "\n")].concat($programs.map(|line| "bin/${part(line, 0)}")),
				env: [("LD_LIBRARY_PATH", "\"/lib/gcc:/lib/z\""), ("PATH", "\"/bin\"")],
				inputs,
				output: report,
				capture: Bool.False,
				tree: "",
			})
			$state.lines.append(lcov)
		} else {
			$state.lines
		}
	}

	# Runs Clippy on every crate of the project in the graph, build scripts
	# included, as `cargo clippy --all-targets -- -D warnings` does for a package
	# and the packages of the project it depends on. Only what those crates
	# depend on is compiled; their own programs are checked and never linked.
	clippy : Context, Str -> List(Str)
	clippy = |ctx, job| {
		var $state = begin(ctx)
		var $checked = []
		var $i = 0
		for u in ctx.units {
			if owner(ctx, u.pkg).member and (u.mode == "build" or u.mode == "test") {
				for d in u.deps {
					$state = emit(ctx, $state, d.index)
				}
				$checked = $checked.append($i)
			}
			$i = $i + 1
		}
		state = $state
		state.lines.concat($checked.map(|i| run({ ..command(ctx, state, i, Clippy), name: "${job}:clippy:${label(ctx, state, i)}" })))
	}

	# Checks the formatting of every target of `member`, as `cargo fmt --check` does.
	format : Str, List(Str), Str, Str, Str -> List(Str)
	format = |arch, sources, crates, job, member| {
		parsed = parse_packages(crates)
		ctx = { arch, coverage: Bool.False, sources, project: parsed, units: [], lto: [], cfg: [] }
		var $editions = []
		var $found = no_package
		for target in parsed.entries {
			p = owner(ctx, target.pkg)
			if p.name == member {
				$found = p
				if !$editions.contains(target.edition) {
					$editions = $editions.append(target.edition)
				}
			}
		}
		p = $found
		if p.name == "" {
			return ["cargo: the workspace has no package named ${member}"]
		}
		commands = $editions.map(
			|edition| {
				files = parsed.entries.keep_if(|t| t.pkg == p.id and t.edition == edition).map(|t| Text.shell(t.src))
				"/bin/rustfmt --check --edition ${edition} --color always ${Str.join_with(files, " ")}"
			},
		)
		inputs = Rust.compiler(arch).concat(Rust.shell).concat(Rust.rustfmt).map(mount).concat(package_inputs(ctx, p, Formatting))
		[
			run({
				name: "${job}:format:${member}",
				argv: ["/bin/sh", "-c", Str.join_with(commands, " && ")],
				env: [("LD_LIBRARY_PATH", Text.quote(Rust.library_path)), ("PATH", "\"/bin\""), ("HOME", "\"/tmp\"")],
				inputs,
				output: "log",
				capture: Bool.True,
				tree: "",
			}),
		]
	}

	# The crates a lockfile pins, as downloads, and the step that asks Cargo what
	# to compile from them. `graphs` names each question and gives its command.
	# A crate from anywhere else is answered with a line that is no step, which
	# stops the build with that line.
	lock : Str, List(Str), List((Str, List(Str))), Str -> List(Str)
	lock = |arch, flags, graphs, lockfile| {
		var $lines = []
		var $sums = []
		var $crates = []
		for block in lockfile.split_on("[[package]]").drop_first(1) {
			field = |key| {
				prefix = "${key} = \""
				found = block.split_on("\n").find_first(|line| line.starts_with(prefix)) ?? ""
				found.drop_prefix(prefix).drop_suffix("\"")
			}
			source = field("source")
			name = "${field("name")}-${field("version")}"
			if source == "registry+https://github.com/rust-lang/crates.io-index" {
				url = "https://static.crates.io/crates/${field("name")}/${name}.crate"
				$lines = $lines.append("cargo:crate:${name}\t{\"fetch\":{\"url\":${Text.quote(url)},\"sha256\":${Text.quote(field("checksum"))},\"format\":\"tar.gz\",\"strip\":1}}")
				$sums = $sums.append("${name} ${field("checksum")}\n")
				$crates = $crates.append(input("cargo:crate:${name}", "source", "crates/${name}"))
			} else if source != "" {
				return ["cargo: ${name} comes from ${source}, and only crates.io and paths in the project are supported"]
			}
		}
		common = Str.join_with(flags.map(Text.shell), " ")
		# `cargo config` takes none of the flags that choose what to build.
		var $config = []
		var $next = Bool.False
		for flag in flags {
			if $next or flag == "--config" or flag.starts_with("--config=") {
				$config = $config.append(Text.shell(flag))
			}
			$next = flag == "--config"
		}
		questions = graphs.map(
			|(name, words)| "/bin/cargo ${Str.join_with(words.map(Text.shell), " ")} --locked --offline --unit-graph -Zunstable-options ${common} | /bin/jq -r -f /tools/units.jq > /out/plan/${name}.tsv",
		)
		script = [
			"set -eo pipefail",
			"/bin/sh /tools/vendor checksums",
			"cd /src",
			"/bin/cargo metadata --format-version 1 --locked --offline ${common} | /bin/jq -r -f /tools/metadata.jq > /out/plan/packages.tsv",
			# The unit graph leaves out what manifests and Cargo's configuration add to the compiler's command.
			"RUSTC_WRAPPER=/tools/record /bin/cargo build -q --workspace --all-targets --locked --offline ${common}",
			": >> /tmp/lints",
			": >> /tmp/rustflags",
			"sort -u /tmp/lints >> /out/plan/packages.tsv",
			"{ printf F; while IFS= read -r flag; do printf '\\t%s' \"\$flag\"; done < /tmp/rustflags; echo; } >> /out/plan/packages.tsv",
			"{ /bin/cargo -Zunstable-options config get --format json env ${Str.join_with($config, " ")} 2>/dev/null || echo '{}'; } | /bin/jq -r -f /tools/env.jq >> /out/plan/packages.tsv",
			# What the compiler says of the target with those flags, as a stable compiler says it.
			"set --",
			"while IFS= read -r flag; do set -- \"\$@\" \"\$flag\"; done < /tmp/rustflags",
			"env -u RUSTC_BOOTSTRAP /rust/bin/rustc --print cfg \"\$@\" > /out/plan/cfg",
		].concat(questions).append("")
		inputs = Rust.compiler(arch)
			.concat(Rust.shell)
			.concat(Rust.jq)
			.map(mount)
			.concat(["vendor", "metadata.jq", "units.jq", "env.jq", "record"].map(tool))
			.concat([input("cargo:checksums", "source", "checksums"), input("cargo:questions", "source", "questions"), input("cargo:skeleton", "tree", "/src")])
			.concat($crates)
		plan = run({
			name: "cargo:plan",
			argv: ["/bin/sh", "questions"],
			env: [
				("CARGO_HOME", "\"/tmp/cargo\""),
				("CARGO_TARGET_DIR", "\"/tmp/target\""),
				("HOME", "\"/tmp\""),
				("LD_LIBRARY_PATH", Text.quote(Rust.library_path)),
				("PATH", "\"/bin\""),
				("RUSTC", "\"/rust/bin/rustc\""),
				# The unit graph is an unstable option of a stable Cargo.
				("RUSTC_BOOTSTRAP", "\"1\""),
			],
			inputs,
			output: "plan",
			capture: Bool.False,
			tree: "out/plan",
		})
		$lines.concat([literal("cargo:checksums", Str.join_with($sums, "")), literal("cargo:questions", Str.join_with(script, "\n")), plan])
	}

	# Answers one request: the argument's lines, then the files it read.
	answer : Str -> Str
	answer = |request| {
		parts = request.split_on("\t")
		words = (parts.first() ?? "").split_on("\n")
		word = |n| words.get(n) ?? ""
		list = |n| if word(n) == "" [] else word(n).split_on("\u(1f)")
		file = |n| Text.content(parts.get(n + 1) ?? "")
		lines = if word(0) == "lock" {
			graphs = words.drop_first(3).map(|graph| (graph.split_on("\u(1f)").first() ?? "", graph.split_on("\u(1f)").drop_first(1)))
			lock(word(1), list(2), graphs, file(0))
		} else if word(0) == "format" {
			format(word(1), list(4), file(0), word(2), word(3))
		} else {
			graph = parse_units(file(2))
			ctx = { arch: word(1), coverage: word(0) == "coverage", sources: list(4), project: parse_packages(file(0)), units: graph.units, lto: lto_modes(graph.units, graph.roots), cfg: parse_cfg(file(1)) }
			if word(0) == "clippy" {
				clippy(ctx, word(2))
			} else {
				tests(ctx, graph.roots, word(2), word(3), word(5))
			}
		}
		Str.join_with(lines, "\n")
	}
}

# What tools/units.jq writes for a library with one dependency and its tests.
# The second listing numbers the same units the other way round.
expect {
	dep = |profile| "U\tregistry+https://github.com/rust-lang/crates.io-index#common@0.2.1\tlib\tlib\tcommon\t/crates/common-0.2.1/src/lib.rs\t2021\tbuild\t\tstd\t0\t0\ttrue\ttrue\tunwind\tfalse\t\t\t${profile}\tfalse\t\t"
	own = |mode, n| "U\tpath+file:///src/core#app@0.1.0\tlib\tlib\tapp\t/src/core/src/lib.rs\t2024\t${mode}\t\t\t0\tline-tables-only\ttrue\ttrue\tunwind\tfalse\t\t\ttest\tfalse\t\t${n}:common:false"
	listed = "P\tregistry+https://github.com/rust-lang/crates.io-index#common@0.2.1\tcommon\t0.2.1\t/crates/common-0.2.1\tregistry\tother\t\tstd\tlibrary\nP\tpath+file:///src/core#app@0.1.0\tapp\t0.1.0\t/src/core\tpath\tmember\t\t\tlibrary\nL\t/src/core\t--warn=unexpected_cfgs\t--check-cfg\tcfg(extra)"
	parsed = Graph.parse_packages(listed)
	context = |text, coverage| {
		graph = Graph.parse_units(text)
		{ arch: "x86_64", coverage, sources: ["Cargo.toml", "core/src", "core/rust/src"], project: { ..parsed, local: parsed.local.append("/src/core/rust") }, units: graph.units, lto: Graph.lto_modes(graph.units, graph.roots), cfg: [] }
	}
	first = context("${own("test", "1")}\n${dep("test")}\nR\t0", Bool.False)
	second = context("${dep("dev")}\n${own("test", "0")}\nR\t1", Bool.False)
	covered = context("${dep("test")}\n${own("test", "0")}\nR\t1", Bool.True)
	a = Graph.begin(first).idents
	b = Graph.begin(second).idents
	c = Graph.begin(covered).idents
	steps = Graph.tests(first, [0], "job", "app", "3")
	compile = steps.get(1) ?? ""
	run = steps.get(2) ?? ""
	library = "libcommon-${a.get(1) ?? ""}.rlib"
	# A crate is named the same however Cargo numbers it and whichever of its two
	# debug profiles asks for it, and only the project's own code changes with coverage.
	a.get(0) == b.get(1) and a.get(1) == b.get(0) and c.get(0) == b.get(0) and c.get(1) != b.get(1)
		and steps.len() == 3
		and (steps.get(0) ?? "").starts_with("rustc:common@0.2.1:lib:common:build:")
		and (steps.get(0) ?? "").contains("\"--cap-lints\",\"allow\"")
		# A downloaded crate is compiled in its own directory.
		and (steps.get(0) ?? "").contains("\"/tools/with-scripts\",\"dir\",\"/crates/common-0.2.1\",\"--\",\"/rust/bin/rustc\"") and (steps.get(0) ?? "").contains("\"/crates/common-0.2.1/src/lib.rs\"")
		and compile.contains("\"--test\"") and compile.contains("\"--extern\",\"common=/tmp/work/deps/${library}\"")
		and compile.contains("\"--warn=unexpected_cfgs\",\"--check-cfg\",\"cfg(extra)\"")
		# A crate in the project is compiled from the project's root.
		and compile.contains("\"/tools/with-scripts\",\"dir\",\"/src\",\"--\",\"/rust/bin/rustc\"")
		and compile.contains("\"core/src/lib.rs\"") and !compile.contains("\"/src/core/src/lib.rs\"")
		# The crate is compiled from its own directory, not from the package nested in it.
		and compile.contains("\"@source:core/src\"") and !compile.contains("core/rust/src")
		and run.starts_with("job:test:app@0.1.0:lib:app:test:")
		and run.contains("\"dir\",\"/src/core\",\"--\",\"/tmp/work/test\"") and run.contains("{\"name\":\"RUST_TEST_THREADS\",\"value\":\"3\"}")
		and run.contains("\"path\":\"/etc/hosts\"")
}

# Clippy checks every crate of the project in the graph, build scripts and the
# project's packages below the checked one included, and compiles the rest.
expect {
	unit = |pkg, kind, name, src, mode, deps| "U\t${pkg}\t${kind}\t${if kind == "custom-build" "bin" else "lib"}\t${name}\t${src}\t2021\t${mode}\t\t\t0\t0\ttrue\ttrue\tunwind\tfalse\t\t\tdev\tfalse\t\t${deps}"
	core = "path+file:///src/core#app@0.1.0"
	util = "path+file:///src/util#util@0.1.0"
	common = "registry+https://github.com/rust-lang/crates.io-index#common@0.2.1"
	listed = "P\t${common}\tcommon\t0.2.1\t/crates/common-0.2.1\tregistry\tother\t\t\tlibrary\nP\t${core}\tapp\t0.1.0\t/src/core\tpath\tmember\t\t\tlibrary\nP\t${util}\tutil\t0.1.0\t/src/util\tpath\tmember\t\t\tlibrary"
	text = Str.join_with(
		[
			unit(common, "lib", "common", "/crates/common-0.2.1/src/lib.rs", "build", ""),
			unit(util, "lib", "util", "/src/util/src/lib.rs", "build", "0:common:false"),
			unit(core, "custom-build", "build_script_build", "/src/core/build.rs", "build", ""),
			unit(core, "custom-build", "build_script_build", "/src/core/build.rs", "run-custom-build", "2:build_script_build:false"),
			unit(core, "lib", "app", "/src/core/src/lib.rs", "build", "1:util:false,3:build_script_build:false"),
			unit(core, "lib", "app", "/src/core/src/lib.rs", "test", "1:util:false,3:build_script_build:false"),
			"R\t4\t5",
		],
		"\n",
	)
	graph = Graph.parse_units(text)
	ctx = { arch: "x86_64", coverage: Bool.False, sources: ["Cargo.toml", "core", "util"], project: Graph.parse_packages(listed), units: graph.units, lto: Graph.lto_modes(graph.units, graph.roots), cfg: [] }
	steps = Graph.clippy(ctx, "lint")
	checks = steps.keep_if(|step| step.starts_with("lint:clippy:"))
	checked = |start| checks.keep_if(|step| step.starts_with("lint:clippy:${start}")).len()
	compiled = |start| steps.keep_if(|step| step.starts_with(start)).len()
	# common, util, the build script and its run are needed; the checked crates are not compiled for it.
	steps.len() == 8 and compiled("rustc:common@0.2.1:") == 1 and compiled("rustc:util@0.1.0:") == 1 and compiled("rustc:app@0.1.0:custom-build:") == 1 and compiled("script:app@0.1.0:") == 1 and compiled("rustc:app@0.1.0:lib:") == 0
		and checks.len() == 4 and checked("util@0.1.0:lib:util:build:") == 1 and checked("app@0.1.0:custom-build:build_script_build:build:") == 1 and checked("app@0.1.0:lib:app:build:") == 1 and checked("app@0.1.0:lib:app:test:") == 1
		and checks.all(|step| step.contains("\"/bin/clippy-driver\"") and step.contains("\"--emit=metadata\"") and step.contains("\"-D\",\"warnings\""))
		# A test of the same package under the same job is another step.
		and Graph.tests(ctx, [5], "lint", "app", "1").all(|step| !checks.contains(step) and !step.starts_with("lint:clippy:"))
}

# The compiler is told of assertions and overflow checks only where its own
# rule, which follows the optimization level, would decide otherwise.
expect {
	flags = |opt, asserts, overflow| {
		text = "U\tpath+file:///src#app@0.1.0\tlib\tlib\tapp\t/src/src/lib.rs\t2021\tbuild\t\t\t${opt}\t0\t${asserts}\t${overflow}\tunwind\tfalse\t\t\tdev\tfalse\t\t\nR\t0"
		graph = Graph.parse_units(text)
		ctx = { arch: "x86_64", coverage: Bool.False, sources: [], project: Graph.parse_packages(""), units: graph.units, lto: Graph.lto_modes(graph.units, graph.roots), cfg: [] }
		Str.join_with(Graph.profile_flags(ctx, 0), " ")
	}
	flags("0", "true", "true") == "-C embed-bitcode=no"
		and flags("0", "false", "true") == "-C embed-bitcode=no -C debug-assertions=off -C overflow-checks=on"
		and flags("0", "true", "false") == "-C embed-bitcode=no -C overflow-checks=off"
		and flags("0", "false", "false") == "-C embed-bitcode=no -C debug-assertions=off"
		and flags("3", "false", "false") == "-C opt-level=3 -C embed-bitcode=no"
		and flags("3", "true", "false") == "-C opt-level=3 -C embed-bitcode=no -C debug-assertions=on -C overflow-checks=off"
		and flags("3", "false", "true") == "-C opt-level=3 -C embed-bitcode=no -C overflow-checks=on"
		and flags("3", "true", "true") == "-C opt-level=3 -C embed-bitcode=no -C debug-assertions=on"
}

# A program that optimizes at its link: 0 the program, 1 a crate only it
# uses, 2 a macro, 3 a crate only the macro uses, 4 a crate both use.
expect {
	modes = |lto| {
		unit = |kind, types, deps| "U\tpath+file:///src#app@0.1.0\t${kind}\t${types}\tapp\t/src/src/lib.rs\t2021\tbuild\t\t\t3\t0\tfalse\tfalse\tunwind\t${lto}\t\t\trelease\tfalse\t\t${deps}"
		text = Str.join_with([unit("bin", "bin", "1:a:false,2:m:false,4:s:false"), unit("lib", "lib", ""), unit("proc-macro", "proc-macro", "3:h:false,4:s:false"), unit("lib", "lib", ""), unit("lib", "lib", ""), "R\t0"], "\n")
		graph = Graph.parse_units(text)
		Graph.lto_modes(graph.units, graph.roots)
	}
	modes("true") == ["run:", "bitcode", "object", "object", "both"]
		and modes("thin") == ["run:thin", "bitcode", "object", "object", "both"]
		and modes("off") == ["off", "off", "object", "object", "off"]
		and modes("false") == ["object", "object", "object", "object", "object"]
}

# A test with its own `main`, a test that starts a program of its package, and
# a library of two kinds.
expect {
	unit = |kind, types, name, src, mode, deps| "U\tpath+file:///src/core#app@0.1.0\t${kind}\t${types}\t${name}\t/src/core/${src}\t2021\t${mode}\t\t\t0\t0\ttrue\ttrue\tunwind\tfalse\t\t\ttest\tfalse\t\t${deps}"
	listed = "P\tpath+file:///src/core#app@0.1.0\tapp\t0.1.0\t/src/core\tpath\tmember\t\t\tlibrary\nH\t/src/core/tests/custom.rs\nF\t--cfg\tfrom_config\t-C\tlink-arg=-Wl,--as-needed,-z,now\t-Clink-arg=-Wl,--gc-sections\t-C\topt-level=1\nE\tGREETING\t\"hello\"\nE\tCARGO_PKG_NAME\t\"elsewhere\""
	text = Str.join_with(
		[
			unit("lib", "lib,cdylib", "app", "src/lib.rs", "build", ""),
			unit("bin", "bin", "tool", "src/main.rs", "build", "0:app:false"),
			unit("test", "bin", "custom", "tests/custom.rs", "test", "0:app:false,1:tool:false"),
			unit("test", "bin", "plain", "tests/plain.rs", "test", "0:app:false,1:tool:false"),
			"R\t2\t3",
		],
		"\n",
	)
	graph = Graph.parse_units(text)
	ctx = { arch: "x86_64", coverage: Bool.False, sources: ["Cargo.toml", "core"], project: Graph.parse_packages(listed), units: graph.units, lto: Graph.lto_modes(graph.units, graph.roots), cfg: [] }
	steps = Graph.tests(ctx, graph.roots, "job", "app", "2")
	covered = { ..ctx, coverage: Bool.True }
	report = Graph.tests(covered, graph.roots, "job", "app", "2").last() ?? ""
	ids = Graph.begin(ctx).idents
	id = |n| ids.get(n) ?? ""
	cids = Graph.begin(covered).idents
	cid = |n| cids.get(n) ?? ""
	found = |start| steps.find_first(|step| step.starts_with(start)) ?? ""
	library = found("rustc:app@0.1.0:lib:app:build:")
	custom = found("rustc:app@0.1.0:test:custom:test:")
	plain = found("rustc:app@0.1.0:test:plain:test:")
	run = found("job:test:app@0.1.0:test:plain:test:")
	exe = "{\"key\":\"@rustc:app@0.1.0:bin:tool:build:${id(1)}\",\"output\":\"tool-${id(1)}\",\"path\":\"/exe/tool\"}"
	steps.len() == 6
		and library.contains("\"--crate-type\",\"lib\",\"--crate-type\",\"cdylib\",\"--emit=link\",\"--out-dir\",\"/built\",\"-C\",\"extra-filename=-${id(0)}\"")
		and library.contains("\"output\":\"built\"") and library.contains("\"tree\":\"built\"")
		and custom.contains("\"--cfg\",\"test\"") and !custom.contains("\"--test\"")
		and plain.contains("\"--test\"") and !plain.contains("\"--cfg\",\"test\"")
		# The library is linked, the program is started.
		and plain.contains("\"--extern\",\"app=/tmp/work/deps/libapp-${id(0)}.rlib\"") and !plain.contains("\"tool=")
		and plain.contains("\"output\":\"built/libapp-${id(0)}.rlib\",\"path\":\"deps/libapp-${id(0)}.rlib\"")
		and plain.contains(exe) and plain.contains("{\"name\":\"CARGO_BIN_EXE_tool\",\"value\":\"/exe/tool\"}")
		and run.contains(exe) and run.contains("{\"name\":\"CARGO_BIN_EXE_tool\",\"value\":\"/exe/tool\"}")
		# What Cargo's configuration adds reaches every compiler and program, except a variable the step sets.
		and steps.all(|step| step.contains("{\"name\":\"GREETING\",\"value\":\"hello\"}") and !step.contains("elsewhere"))
		# An argument for a C compiler in front of the linker is taken apart.
		and [library, custom, plain].all(|step| step.contains("\"--cfg\",\"from_config\",\"-C\",\"link-arg=--as-needed\",\"-C\",\"link-arg=-z\",\"-C\",\"link-arg=now\",\"-C\",\"link-arg=--gc-sections\",\"-C\",\"opt-level=1\"]"))
		# A coverage report reads every program that ran, the one a test starts
		# included, each once and whatever the order of the tests.
		and report.contains("\"bin/custom-${cid(2)}\"") and report.contains("\"bin/plain-${cid(3)}\"") and report.contains("\"bin/tool-${cid(1)}\"")
		# Once as an argument and once as a file.
		and report.split_on("\"bin/tool-${cid(1)}\"").len() == 3
		and report.contains("\"output\":\"tool-${cid(1)}\",\"path\":\"bin/tool-${cid(1)}\"")
		and report.contains("\"output\":\"profiles\",\"path\":\"/profiles/plain-${cid(3)}\"")
		and report.starts_with("job:app.info\t") and Graph.tests(covered, [3, 2], "job", "app", "2").last() == Ok(report)
}

# A build script hears of the profile, the features and the target as under Cargo.
expect {
	unit = |mode, deps| "U\tpath+file:///src#app@0.1.0\tcustom-build\tbin\tbuild_script_build\t/src/build.rs\t2021\t${mode}\t\ta.b-c,std\t1\t0\ttrue\ttrue\tunwind\tfalse\t\t\tdev\tfalse\t\t${deps}"
	graph = Graph.parse_units("${unit("build", "")}\n${unit("run-custom-build", "0:build_script_build:false")}\nR\t1")
	listed = "P\tpath+file:///src#app@0.1.0\tapp\t1.0.0-rc.1+b-2\t/src\tpath\tmember\t\t\tprograms"
	ctx = { arch: "x86_64", coverage: Bool.False, sources: [], project: Graph.parse_packages(listed), units: graph.units, lto: Graph.lto_modes(graph.units, graph.roots), cfg: Graph.parse_cfg("debug_assertions\npanic=\"unwind\"\ntarget_has_atomic\ntarget_has_atomic=\"8\"\ntarget_has_atomic=\"ptr\"\nunix") }
	step = (Graph.emit(ctx, Graph.begin(ctx), 1).lines.get(1) ?? "")
	told = |name, value| step.contains("{\"name\":\"${name}\",\"value\":\"${value}\"}")
	ctx.cfg == [("CARGO_CFG_PANIC", "\"unwind\""), ("CARGO_CFG_TARGET_HAS_ATOMIC", "\"8,ptr\""), ("CARGO_CFG_UNIX", "\"\"")]
		and told("PROFILE", "debug") and told("OPT_LEVEL", "1") and told("CARGO_CFG_FEATURE", "a.b-c,std") and told("CARGO_CFG_DEBUG_ASSERTIONS", "")
		and told("CARGO_FEATURE_A.B_C", "1") and told("CARGO_FEATURE_STD", "1") and told("CARGO_CFG_TARGET_HAS_ATOMIC", "8,ptr")
		and told("CARGO_PKG_VERSION_MAJOR", "1") and told("CARGO_PKG_VERSION_PATCH", "0") and told("CARGO_PKG_VERSION_PRE", "rc.1")
		and !step.contains("\"CXX\"")
}

# Which of the project's files a package's steps see. The root is a package
# here, with two packages below it.
expect {
	listed = "P\tpath+file:///src#root@0.1.0\troot\t0.1.0\t/src\tpath\tmember\t\t\tlibrary\nP\tpath+file:///src/a#a@0.1.0\ta\t0.1.0\t/src/a\tpath\tmember\t\t\tlibrary\nP\tpath+file:///src/b#b@0.1.0\tb\t0.1.0\t/src/b\tpath\tmember\t\t\tlibrary\nT\tpath+file:///src#root@0.1.0\tlib\troot\t/src/src/lib.rs\t2021\nT\tpath+file:///src/a#a@0.1.0\tlib\ta\t/src/a/src/lib.rs\t2021"
	project = Graph.parse_packages(listed)
	ctx = { arch: "x86_64", coverage: Bool.False, sources: ["Cargo.toml", "Cargo.lock", ".cargo/config.toml", "src", "a", "b/src", "b/README.md", "rustfmt.toml", "clippy.toml", "shared"], project, units: [], lto: [], cfg: [] }
	seen = |id, reader| Graph.package_inputs(ctx, project.crates.get(id) ?? Graph.no_package, reader).map(|mounted| (mounted.split_on("\"path\":\"/src/").last() ?? "").drop_suffix("\"}"))
	# What only Cargo reads reaches no step, but for the manifest of the package at the root.
	seen("path+file:///src/a#a@0.1.0", Compiling) == ["a", "shared"]
		and seen("path+file:///src/a#a@0.1.0", Formatting) == ["a", "rustfmt.toml", "shared"]
		and seen("path+file:///src/b#b@0.1.0", Linting) == ["b/src", "b/README.md", "clippy.toml", "shared"]
		and seen("path+file:///src#root@0.1.0", Compiling) == ["Cargo.toml", "src", "shared"]
}

expect {
	lockfile = "version = 4\n\n[[package]]\nname = \"app\"\nversion = \"0.1.0\"\n\n[[package]]\nname = \"common\"\nversion = \"0.2.1\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\nchecksum = \"ab\"\n"
	steps = Graph.lock("x86_64", ["--config", "a=\"b c\"", "--features", "x"], [("test-app", ["test", "-p", "app"])], lockfile)
	other = Graph.lock("x86_64", [], [], lockfile.replace_each("registry+https://github.com/rust-lang/crates.io-index", "git+https://example.com/common"))
	steps.len() == 4
		and (steps.get(0) ?? "") == "cargo:crate:common-0.2.1\t{\"fetch\":{\"url\":\"https://static.crates.io/crates/common/common-0.2.1.crate\",\"sha256\":\"ab\",\"format\":\"tar.gz\",\"strip\":1}}"
		and (steps.get(1) ?? "") == "cargo:checksums\t{\"text\":{\"bytes\":\"common-0.2.1 ab\\n\"}}"
		and (steps.get(2) ?? "").contains("/bin/cargo test -p app --locked --offline --unit-graph -Zunstable-options --config 'a=\\\"b c\\\"' --features x | /bin/jq -r -f /tools/units.jq > /out/plan/test-app.tsv")
		# `cargo config` is asked with the configuration flags alone.
		and (steps.get(2) ?? "").contains("config get --format json env --config 'a=\\\"b c\\\"' 2>/dev/null")
		and (steps.get(3) ?? "").contains("\"path\":\"crates/common-0.2.1\"")
		# A step line has a tab; a line without one stops the build with its message.
		and other == ["cargo: common-0.2.1 comes from git+https://example.com/common, and only crates.io and paths in the project are supported"]
}
