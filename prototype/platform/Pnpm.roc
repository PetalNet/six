import Build

## Installs a workspace with the pnpm that it pins, from tarballs that Six
## downloads and verifies, and runs its package scripts as cached actions.
Pnpm := [].{
	Spec : {
		## Prefixes the names of the tasks.
		name : Str,
		group : Str,

		## The directory of pnpm-lock.yaml, or empty for the plan's own.
		root : Str,

		## The toolchain that supplies Node: `Node.file`, `Node.release`, or a
		## lock such as `Build.ready("node.lock")`.
		node : Build(Str),

		## pnpm's npm integrity, if `packageManager` pins a version without a hash.
		integrity : Str,

		## Files besides package.json that pnpm reads to install, such as
		## `pnpm-workspace.yaml`, `.npmrc` and patches.
		config : List(Str),

		## Files and directories outside the members that every script can read.
		## Changing one reruns them all.
		sources : List(Str),

		## The scripts that build a member, in order, and the paths they write.
		## A member may lack any of them.
		scripts : List(Str),
		outputs : List(Str),
		env : List(Build.Env),
	}

	Workspace : {
		## The directories of the workspace's members, without the root package.
		members : List(Str),
		build : (Str -> Build(Build.Built)),
		run : (Command -> Build(Build.Built)),
	}

	## Runs `pnpm` with `args` in a member's directory, or in the root for `.`.
	## Its outputs are `log`, which holds what pnpm printed, and `files`, a
	## directory with those of the paths in `outputs` that exist afterwards.
	## `sources` adds files that only this command reads, relative to the root,
	## and `inputs` adds what other builds made. Commands share one read-only
	## install. `Copied` gives this one its own, for tools such as `elm-pages`
	## that write inside packages.
	Command : { name : Str, group : Str, member : Str, args : List(Str), modules : [Shared, Copied], sources : List(Str), inputs : List(Build.Input), outputs : List(Str) }

	## Installs the packages that pnpm-lock.yaml pins. From version 10, pnpm runs
	## the install scripts of the packages that the workspace allows, without a
	## network. The workspace's own hooks, such as `prepare`, do not run.
	workspace : Spec -> Build(Workspace)
	workspace = |spec| spec.node.and_then(|toolchain| install_with(spec, toolchain)).with_origins([npm])

	## Runs the build scripts of a member, after those of the members it uses.
	## The output `files` holds what they wrote, relative to the member.
	build : Workspace, Str -> Build(Build.Built)
	build = |self, member| (self.build)(member)

	## Runs a command that sees the members its own member uses, or all of them
	## in the root, each with its built files.
	run : Workspace, Command -> Build(Build.Built)
	run = |self, command| (self.run)(command)
}

install_with : Pnpm.Spec, Str -> Build(Pnpm.Workspace)
install_with = |spec, toolchain| Build.all([
	Build.read_source(under(spec.root, "pnpm-lock.yaml"), |text| Ok(text)),
	Build.read_source(under(spec.root, "package.json"), |text| Ok(text)),
	Build.task("${spec.name}:node", "pnpm", Capture({ toolchain, argv: [node_path, "-p", "process.arch + ' ' + (process.report.getReport().header.glibcVersionRuntime ? 'glibc' : 'musl') + '\\n' + process.versions.node"], env: [], inputs: [], output: "platform" })).and_then(
		|built| Build.read(built, "platform", |text| Ok(text.trim())),
	),
]).and_then(
	|texts| match texts {
		[lock, manifest, probed] => {
			(platform_name, version) = match probed.split_first("\n") {
				Ok({ before, after }) => (before, after)
				Err(_) => (probed, "")
			}
			match (read_lock(documents(lock).main, platform_name, version), pinned_pnpm(manifest, documents(lock).tools, platform_name, spec.integrity)) {
				(Ok(locked), Ok(pnpm)) => Build.all(
					members_of(locked).map(|path| Build.read_source(under(spec.root, "${path}/package.json"), |text| Ok({ path, runs: text.contains("\"bin\"") }))),
				).map(|members| describe(spec, toolchain, locked, pnpm, members.keep_if(|{ runs, .. }| runs).map(|{ path, .. }| path)))
				(Err(message), _) => Build.fail(message)
				(_, Err(message)) => Build.fail(message)
			}
		}
		_ => Build.fail("the workspace is incomplete")
	},
)

npm = "https://registry.npmjs.org"

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else if (path == "." or path == "") root else "${root}/${path}"

## A tarball in npm's registry. `path` is where the registry serves it.
Tarball : { id : Str, path : Str, digest : Build.Digest }

## An importer's directory, with the members and the other directories that it
## links, itself or through the packages that it uses.
Importer : { path : Str, links : List(Str), locals : List(Str) }

## `local` holds the directories and tarballs that `file:` dependencies name.
Locked : { importers : List(Importer), tarballs : List(Tarball), local : List(Str) }

members_of : Locked -> List(Str)
members_of = |{ importers, .. }| importers.map(|{ path, .. }| path).drop_if(|path| path == ".")

## A dependency as an importer or a package names it.
Reference : { name : Str, version : Str }

## Every directory that `link:` names among the packages these references
## reach, relative to the workspace.
stored_links : Dict(Str, List(Reference)), List(Reference) -> List(Str)
stored_links = |snapshots, references| {
	var $seen = Dict.empty()
	var $links = []
	var $next = references
	while !$next.is_empty() {
		step = $next.map(|{ name, version }| [version, "${name}@${version}"]).join().fold(
			{ seen: $seen, found: [] },
			|{ seen, found }, id| match snapshots.get(id) {
				Ok(uses) if !seen.contains(id) => { seen: seen.insert(id, {}), found: found.concat(uses) }
				_ => { seen, found }
			},
		)
		$seen = step.seen
		$links = $links.concat(step.found.keep_if(|{ version, .. }| version.starts_with("link:")).map(|{ version, .. }| version.drop_prefix("link:")))
		$next = step.found
	}
	$links
}

## A path in the workspace, given relative to `from`.
confine : Str, Str, Str -> Try(Str, Str)
confine = |user, from, path| {
	found = resolve(from, path)
	if (path.starts_with("/") or found == ".." or found.starts_with("../")) Err("${user} uses ${path}, which is outside the workspace") else Ok(found)
}

## Whether one of `directories` is `path` or holds it.
covers : List(Str), Str -> Bool
covers = |directories, path| directories.any(|directory| directory == path or path.starts_with("${directory}/"))

unique : List(Str) -> List(Str)
unique = |paths| paths.fold([], |kept, path| if (kept.contains(path)) kept else kept.append(path))

## The paths that no other one holds.
outermost : List(Str) -> List(Str)
outermost = |paths| unique(paths).drop_if(|path| paths.any(|other| path.starts_with("${other}/")))

## From version 11, pnpm can put a document before the lockfile itself. It pins
## pnpm, and is empty here if there is none.
documents : Str -> { tools : Str, main : Str }
documents = |text| match text.replace_each("\r\n", "\n").split_first("\n---\n") {
	Ok({ before, after }) if before.starts_with("---\n") => { tools: before, main: after }
	_ => { tools: "", main: text }
}

## The entries of a top-level mapping in the YAML that pnpm writes: each key
## with the lines beneath it.
entries : Str, Str -> List({ key : Str, lines : List(Str) })
entries = |text, section| text.replace_each("\r\n", "\n").split_on("\n").fold(
	{ inside: Bool.False, found: [] },
	|{ inside, found }, line| if line == "" {
		{ inside, found }
	} else if !line.starts_with(" ") {
		{ inside: line == "${section}:", found }
	} else if !inside {
		{ inside, found }
	} else if line.starts_with("  ") and !line.starts_with("   ") {
		{ inside, found: found.append({ key: unquote(line.trim().drop_suffix(" {}").drop_suffix(":")), lines: [] }) }
	} else {
		match found.last() {
			Ok(entry) => { inside, found: found.drop_last(1).append({ ..entry, lines: entry.lines.append(line.trim()) }) }
			Err(_) => { inside, found }
		}
	},
).found

unquote : Str -> Str
unquote = |text| text.drop_prefix("'").drop_suffix("'")

read_lock : Str, Str, Str -> Try(Locked, Str)
read_lock = |text, platform_name, node_version| {
	if !text.starts_with("lockfileVersion: '9.0'") {
		return Err("pnpm-lock.yaml does not have version 9.0, which pnpm 9 to 12 write")
	}
	listed = entries(text, "importers")
	paths = listed.map(|{ key, .. }| key)
	linking = text.contains(": link:")
	snapshots = if (linking) entries(text, "snapshots").fold(Dict.empty(), |all, { key, lines }| all.insert(key, lines.map(reference).join())) else Dict.empty()
	importers = listed.map_try(
		|{ key, lines }| {
			uses = lines.fold(
				{ name: "", found: [] },
				|{ name, found }, line| if line.starts_with("version: ") {
					{ name, found: found.append({ name, version: unquote(line.drop_prefix("version: ")) }) }
				} else {
					{ name: if (line.ends_with(":")) unquote(line.drop_suffix(":")) else name, found }
				},
			).found
			own = uses.keep_if(|{ version, .. }| version.starts_with("link:")).map_try(|{ version, .. }| confine(key, key, version.drop_prefix("link:")))?
			stored = (if (linking) stored_links(snapshots, uses) else []).map_try(|path| confine(key, ".", path))?
			linked = unique(own.concat(stored))

			# A link may lead inside a member, which stands for it.
			owner = |path| if (paths.contains(path)) Ok(path) else paths.find_first(|member| path.starts_with("${member}/"))
			Ok({
				path: key,
				links: unique(linked.map(|path| owner(path).map_ok(|member| [member]) ?? []).join()),
				locals: linked.keep_if(|path| owner(path).is_err()),
			})
		},
	)?
	found = entries(text, "packages").keep_if(|{ lines, .. }| installs(lines, platform_name)).map_try(|{ key, lines }| locate(key, lines))?
	for place in found {
		match place {
			Runtime(version) if version != node_version => {
				return Err("pnpm-lock.yaml pins Node ${version}, but the plan's Node is ${node_version}. Set `node` to `Node.file(\"pnpm-lock.yaml\", Glibc)`, or refresh the lockfile.")
			}
			_ => {}
		}
	}
	Ok({
		importers,
		tarballs: found.map(
			|place| match place {
				Registry(pin) => [pin]
				_ => []
			},
		).join(),
		local: found.map(
			|place| match place {
				Local(path) => [path]
				_ => []
			},
		).join(),
	})
}

## Reads `name: version` from a package's dependencies in the lockfile.
reference : Str -> List(Reference)
reference = |line| match line.split_first(": ") {
	Ok({ before, after }) => [{ name: unquote(before), version: unquote(after) }]
	Err(_) => []
}

## Follows a relative link from a directory in the workspace.
resolve : Str, Str -> Str
resolve = |from, link| {
	parts = from.split_on("/").concat(link.split_on("/")).fold(
		[],
		|done, part| match part {
			"." => done
			"" => done
			".." if !done.is_empty() and done.last() != Ok("..") => done.drop_last(1)
			_ => done.append(part)
		},
	)
	if (parts.is_empty()) "." else Str.join_with(parts, "/")
}

## Whether a package is for a platform, such as `x64 musl`. pnpm skips the others.
installs : List(Str), Str -> Bool
installs = |lines, platform_name| [("os", "linux"), ("cpu", (platform_name.split_first(" ").map_ok(|{ before, .. }| before) ?? "")), ("libc", (platform_name.split_first(" ").map_ok(|{ after, .. }| after) ?? ""))].all(
	|(field, ours)| match lines.find_first(|line| line.starts_with("${field}: [")) {
		Err(_) => Bool.True
		Ok(line) => {
			listed = line.drop_prefix("${field}: [").drop_suffix("]").split_on(",").map(|name| unquote(name.trim()))
			listed.contains(ours) or listed.contains("any") or (listed.all(|name| name.starts_with("!")) and !listed.contains("!${ours}"))
		}
	},
)

## Where a package comes from: npm's registry, a path in the workspace, or a
## release of Node, which `devEngines.runtime` makes a dependency.
Place : [Registry(Tarball), Local(Str), Runtime(Str)]

locate : Str, List(Str) -> Try(Place, Str)
locate = |id, lines| if id.starts_with("node@runtime:") {
	Ok(Runtime(id.drop_prefix("node@runtime:")))
} else {
	resolution = lines.find_first(|line| line.starts_with("resolution: {")) ?? ""
	fields = resolution.drop_prefix("resolution: {").drop_suffix("}").split_on(", ")
	field = |key| fields.find_first(|text| text.starts_with("${key}: ")).map_ok(|text| unquote(text.drop_prefix("${key}: ")))
	sha512 = (field("integrity") ?? "").starts_with("sha512-")
	match (field("directory"), field("tarball"), id.split_last("@")) {
		(Ok(directory), _, _) => local_path(id, directory)
		(_, Ok(file), _) if file.starts_with("file:") and sha512 => local_path(id, file.drop_prefix("file:"))
		(_, Err(_), Ok({ before: package_name, after: version })) if sha512 => Ok(
			Registry({
				id,
				path: tarball_path(package_name, version),
				digest: Integrity(field("integrity") ?? ""),
			}),
		)
		_ => Err("pnpm-lock.yaml: ${id} is not a local path or a tarball from npm's registry with a SHA-512 integrity")
	}
}

local_path : Str, Str -> Try(Place, Str)
local_path = |id, path| match confine(id, ".", path) {
	Ok(".") => Err("pnpm-lock.yaml: ${id} is the whole workspace")
	Ok(found) => Ok(Local(found))
	Err(message) => Err("pnpm-lock.yaml: ${message}")
}

tarball_path : Str, Str -> Str
tarball_path = |package_name, version| {
	file = package_name.split_last("/").map_ok(|{ after, .. }| after) ?? package_name
	"${package_name}/-/${file}-${version}.tgz"
}

## The pnpm to run. `command` starts it, given the directory of its package.
Tool : { tarball : Tarball, command : (Str -> List(Str)), flags : List(Str) }

pinned_pnpm : Str, Str, Str, Str -> Try(Tool, Str)
pinned_pnpm = |manifest, tools, platform_name, integrity| {
	parsed : Try({ packageManager : Str }, _)
	parsed = Json.parse(manifest)
	pin = match parsed {
		Ok({ packageManager }) => packageManager
		Err(_) => entries(tools, "packages").find_first(|{ key, .. }| key.starts_with("pnpm@")).map_ok(|{ key, .. }| key) ?? ""
	}
	(version, hash) = match pin.drop_prefix("pnpm@").split_first("+sha512.") {
		Ok({ before, after }) => (before, after)
		Err(_) => (pin.drop_prefix("pnpm@"), "")
	}
	major = version.split_on(".").first() ?? ""
	locked = |name| match entries(tools, "packages").find_first(|{ key, .. }| key == "${name}@${version}") {
		Ok({ key, lines }) => match locate(key, lines) {
			Ok(Registry(tarball)) => Ok(tarball)
			_ => Err("")
		}
		Err(_) => Err("")
	}
	if !pin.starts_with("pnpm@") or !["9", "10", "11", "12"].contains(major) {
		Err("package.json must pin pnpm 9, 10, 11 or 12 in packageManager")
	} else if major == "12" {
		# The pnpm package only finds a native executable, which has its own.
		executable = "@pnpm/exe.linux-${platform_name.replace_each(" glibc", "").replace_each(" ", "-")}"
		match locked(executable) {
			Ok(tarball) => Ok({ tarball, command: |directory| ["${directory}/pnpm"], flags: newer })
			Err(_) => Err("pnpm-lock.yaml does not pin ${executable}@${version}; run `pnpm install` with pnpm ${version} and commit the lockfile")
		}
	} else {
		described = |digest| {
			tarball: { id: "pnpm@${version}", path: tarball_path("pnpm", version), digest },
			command: |directory| [node_path, "${directory}/bin/pnpm.cjs"],
			flags: match major {
				"9" => ["--ignore-scripts"]
				"10" => [allowed_only]
				_ => newer
			},
		}
		match locked("pnpm") {
			_ if hash != "" => Ok(described(Sha512(hash)))
			_ if integrity != "" => Ok(described(Integrity(integrity)))
			Ok({ digest, .. }) => Ok(described(digest))
			Err(_) => Err("package.json pins ${pin} without a hash; run `corepack use ${pin}`, or give its integrity in the plan")
		}
	}
}

# Only the packages that the workspace lists may run install scripts, even if it
# allows all. pnpm 9 also runs those that it does not list, so there none run.
allowed_only = "--config.dangerously-allow-all-builds=false"

# From version 11, pnpm asks the registry how old each locked package is and who
# published it. That is a check on changes to the lockfile, and needs a network.
# It also lets a project keep packages in pnpm's store, which no output holds.
newer = [allowed_only, "--config.minimum-release-age=0", "--config.trust-policy=off", "--config.enable-global-virtual-store=false"]

download : Tarball, Build.Unpack -> Build(Build.Built)
download = |{ id, path, digest }, unpack| Build.fetch({ name: "//npm:${id}", group: "pnpm", url: "${npm}/${path}", digest, unpack })

## `running` holds the members that may declare executables.
describe : Pnpm.Spec, Str, Locked, Tool, List(Str) -> Pnpm.Workspace
describe = |spec, toolchain, locked, pinned, running| {
	{ importers, tarballs, local } = locked
	pnpm_tool = download(pinned.tarball, TarGz({ strip: 1 }))
	members = members_of(locked)
	modules = |path| under(path, "node_modules")
	checkout = |paths| paths.map(|path| Build.source(under(spec.root, path), path))
	manifests = ["package.json"].concat(spec.config)

	## A directory without what a local install or build may have left there.
	clean = |path, extra| {
		holds = members.keep_if(|member| member.starts_with("${path}/")).map(|member| member.drop_prefix("${path}/"))
		built = |member| ["node_modules"].concat(if (members.contains(under(path, member))) spec.outputs else []).map(|name| under(member, name))
		Build.source_without(under(spec.root, path), path, [""].concat(holds).map(built).join().concat(extra))
	}
	member_source = |path| clean(path, members.keep_if(|other| other.starts_with("${path}/")).map(|other| other.drop_prefix("${path}/")))

	# pnpm links an executable only if its file exists. Installing from the
	# files alone keeps other edits to a member from repeating the install.
	install_local = outermost(local.concat(importers.map(|{ locals, .. }| locals).join()))
	executables = Build.all(
		running.drop_if(|path| covers(install_local, path)).map(
			|path| Build.task(
				"${spec.name}/${path}:bin",
				"pnpm",
				Run({ toolchain, argv: [node_path, "-e", bin_script, path], env: base_env, inputs: [member_source(path)], outputs: [Build.output("files", "files")] }),
			).map(|built| Build.overlay(built, "files", path)),
		),
	)

	install = Build.all(tarballs.map(|pin| download(pin, File))).and_then(
		|fetched| executables.and_then(
			|bins| pnpm_tool.and_then(
				|pnpm| Build.task(
					"${spec.name}:install",
					"pnpm",
					Run({
						toolchain,
						argv: [node_path, ".six/install.mjs", Str.join_with(importers.map(|{ path, .. }| path), "\n")].concat((pinned.command)(".six/pnpm")).concat(pinned.flags),
						env: base_env.append({ name: "CI", value: "true" }),
						inputs: checkout(
							manifests.append("pnpm-lock.yaml").concat(members.map(|path| "${path}/package.json")).drop_if(|path| covers(install_local, path)),
						).concat(install_local.map(|path| clean(path, []))).concat(bins).concat(
							tarballs.map_with_index(|{ path, .. }, i| Build.artifact(fetched.get(i) ?? pnpm, "source", ".six/registry/${path}")),
						).concat([Build.artifact(pnpm, "source", ".six/pnpm"), Build.text(install_script, ".six/install.mjs")]),
						outputs: importers.map(|{ path, .. }| Build.tree(modules(path), modules(path))),
					}),
				),
			),
		),
	)

	## Every member that `path` links, directly or through others.
	reaches = |path| {
		var $found = []
		var $next = links_of(importers, path)
		while !$next.is_empty() {
			new = $next.drop_if(|link| $found.contains(link) or link == ".")
			added = unique(new)
			$found = $found.concat(added)
			$next = added.map(|link| links_of(importers, link)).join()
		}
		$found
	}

	build_name = |path| "${spec.name}/${path}:build"

	## What a script finds in the workspace: the members in `visible`, with the
	## built files of those in `ready`.
	scene = |installed, pnpm, stored, sources, visible, ready| {
		stated = unique(manifests.concat(spec.sources).concat(sources))
		linked = importers.keep_if(|{ path, .. }| path == "." or visible.contains(path)).map(|{ locals, .. }| locals).join()
		others = outermost(linked).drop_if(|path| covers(stated, path))
		checkout(stated).concat(visible.map(member_source)).concat(others.map(|path| clean(path, []))).concat(["."].concat(visible).map(|path| Build.artifact(installed, modules(path), stored(path)))).concat(
			ready.map(|path| Build.overlay({ producer: build_name(path) }, "files", path)),
		).concat([
			Build.artifact(pnpm, "source", "node_modules/.six/pnpm"),
			Build.text("#!/bin/sh\nexec ${Str.join_with((pinned.command)(Build.input_path("node_modules/.six/pnpm")), " ")} \"\$@\"\n", "node_modules/.six/bin/pnpm"),
		])
	}

	aside = |path| ".six/modules/${modules(path)}"
	copy = |path| {
		to = quote(Build.input_path(modules(path)))
		"mkdir -p ${to} && cp -a ${quote(Build.input_path(aside(path)))}/. ${to}"
	}
	script = |name, group, path, commands, copied, sources, others, outputs, visible, ready| install.and_then(
		|installed| pnpm_tool.and_then(
			|pnpm| Build.task(
				name,
				group,
				RunIn({
					directory: if (path == ".") "" else path,
					stdout: "log",
					toolchain,
					argv: ["/bin/sh", "-c", collect((if (copied) ["."].concat(visible).map(copy) else []).concat(commands)), "six"].concat(outputs),
					env: base_env.concat([
						{ name: "npm_config_verify_deps_before_run", value: "false" },
						{ name: "pnpm_config_verify_deps_before_run", value: "false" },

						# Six supplies the pinned pnpm, so pnpm need not look for it.
						{ name: "pnpm_config_pm_on_fail", value: "ignore" },
					]).concat(spec.env),
					inputs: scene(installed, pnpm, if (copied) aside else modules, sources, visible, ready).concat(others),
					outputs: [Build.output("files", "files")],
				}),
			),
		),
	)

	build_one = |path| {
		used = reaches(path).drop_if(|other| other == path)
		script(build_name(path), "pnpm", path, spec.scripts.map(|name| "pnpm run --if-present ${quote(name)}"), Bool.False, [], [], spec.outputs, used.append(path), used)
	}
	build = |path| if !members.contains(path) {
		Build.fail("${path} is not a member of the workspace")
	} else {
		Build.all(reaches(path).drop_if(|other| other == path).append(path).map(build_one)).map(|_| { producer: build_name(path) })
	}
	run = |command| {
		seen = if (command.member == ".") members else reaches(command.member).drop_if(|other| other == command.member).append(command.member)
		Build.all(seen.map(build)).and_then(
			|_| script(command.name, command.group, command.member, ["pnpm ${Str.join_with(command.args.map(quote), " ")}"], command.modules == Copied, command.sources, command.inputs, command.outputs, seen, seen),
		)
	}
	{ members, build, run }
}

links_of : List(Importer), Str -> List(Str)
links_of = |importers, path| importers.find_first(|importer| importer.path == path).map_ok(|importer| importer.links) ?? []

node_path = "/usr/local/bin/node"

base_env = [
	{ name: "HOME", value: "/tmp" },
	{ name: "PATH", value: "${Build.input_path("node_modules/.six/bin")}:/usr/local/bin:/usr/bin:/bin" },
]

quote : Str -> Str
quote = |text| "'${text.replace_each("'", "'\\''")}'"

## Runs the commands, then keeps those of the paths in `$@` that exist.
collect : List(Str) -> Str
collect = |commands| Str.join_with(
	["set -e"].concat(commands).concat([
		"mkdir /tmp/out/files",
		"for path; do",
		"  [ -e \"\$path\" ] || continue",
		"  mkdir -p \"/tmp/out/files/\$(dirname \"\$path\")\"",
		"  cp -R \"\$path\" \"/tmp/out/files/\$path\"",
		"done",
	]),
	"\n",
)

## Copies the files that a member's package.json declares as executables.
bin_script : Str
bin_script = Str.join_with(
	[
		"const { cpSync, existsSync, mkdirSync, readFileSync } = require(\"node:fs\");",
		"const { join, normalize } = require(\"node:path\");",
		"const member = process.argv[1];",
		"const { bin, directories } = JSON.parse(readFileSync(join(member, \"package.json\"), \"utf8\"));",
		"mkdirSync(\"/tmp/out/files\");",
		"for (const file of [...(typeof bin === \"string\" ? [bin] : Object.values(bin ?? {})), directories?.bin ?? []].flat().map(normalize)) {",
		"  if (file.startsWith(\"..\") || !existsSync(join(member, file))) continue;",
		"  cpSync(join(member, file), join(\"/tmp/out/files\", file), { recursive: true, dereference: true });",
		"}",
	],
	"\n",
)

## Serves the downloaded tarballs to pnpm on this sandbox's own loopback, then
## drops the files where pnpm records the time of the install. If the lockfile
## pins Node, pnpm gets a package that runs the toolchain's copy of it, so the
## sandbox's lockfile names that package instead of a release on nodejs.org.
install_script : Str
install_script = Str.join_with(
	[
		"import { spawn } from \"node:child_process\";",
		"import { createHash } from \"node:crypto\";",
		"import { createReadStream, existsSync, lstatSync, mkdirSync, readFileSync, rmSync, writeFileSync } from \"node:fs\";",
		"import { createServer } from \"node:http\";",
		"import { gzipSync } from \"node:zlib\";",
		"const wrapper = \"#!/bin/sh\\nexec ${node_path} \\\"$@\\\"\\n\";",
		"const lock = readFileSync(\"pnpm-lock.yaml\", \"utf8\").replaceAll(\"\\r\\n\", \"\\n\");",
		"const releases = /(\\n  node@runtime:.*\\n    resolution:\\n      type: variations\\n      variants:\\n)((?: {8}.*\\n)+)/g;",
		"if (releases.test(lock)) {",
		"  const file = Buffer.from(wrapper);",
		"  const header = Buffer.alloc(512);",
		"  const field = (offset, text) => header.write(text, offset);",
		"  field(0, \"node/bin/node\"), field(100, \"0000755\"), field(108, \"0000000\"), field(116, \"0000000\");",
		"  field(124, file.length.toString(8).padStart(11, \"0\")), field(136, \"0\".repeat(11)), field(148, \" \".repeat(8)), field(156, \"0\"), field(257, \"ustar\\x0000\");",
		"  field(148, header.reduce((sum, byte) => sum + byte, 0).toString(8).padStart(6, \"0\") + \"\\0\");",
		"  const tarball = gzipSync(Buffer.concat([header, file, Buffer.alloc(512 - file.length + 1024)]));",
		"  mkdirSync(\".six/registry\", { recursive: true });",
		"  writeFileSync(\".six/registry/node.tgz\", tarball);",
		"  const integrity = \"sha256-\" + createHash(\"sha256\").update(tarball).digest(\"base64\");",
		"  writeFileSync(\"pnpm-lock.yaml\", lock.replace(releases, (_, start, variants) => start + [",
		"    \"        - resolution:\", \"            archive: tarball\", variants.match(/ {12}bin:(\\n {14}.*|.+)(?=\\n)/)[0], \"            integrity: \" + integrity,",
		"    \"            type: binary\", \"            url: http://127.0.0.1:4873/node.tgz\", \"          targets:\\n\" + [\"\", \"              libc: musl\\n\"].map((libc) => \"            - cpu: \" + process.arch + \"\\n              os: linux\\n\" + libc).join(\"\"),",
		"  ].join(\"\\n\")));",
		"}",
		"const missing = [];",
		"const members = process.argv[2].split(\"\\n\");",
		"// The workspace's own hooks need sources that this action does not read.",
		"for (const path of members.map((member) => member + \"/package.json\")) {",
		"  const manifest = JSON.parse(readFileSync(path, \"utf8\"));",
		"  const hooks = Object.keys(manifest.scripts ?? {}).filter((name) => /^(pnpm:devPreinstall|(pre|post)?(install|prepare)|prepublish)$/.test(name));",
		"  for (const name of hooks) delete manifest.scripts[name];",
		"  if (hooks.length) writeFileSync(path, JSON.stringify(manifest, null, 2));",
		"}",
		"createServer((request, response) => {",
		"  const path = \".six/registry\" + decodeURIComponent(request.url);",
		"  if (path.endsWith(\".tgz\") && existsSync(path)) return createReadStream(path).pipe(response);",
		"  missing.push(request.url);",
		"  response.writeHead(404).end();",
		"}).listen(4873, \"127.0.0.1\", () => {",
		"  const [pnpm, ...first] = process.argv.slice(3);",
		"  const flags = [\"--frozen-lockfile\", \"--config.save=false\", \"--store-dir\", \"/tmp/store\", \"--registry\", \"http://127.0.0.1:4873/\", \"--reporter\", \"append-only\"];",
		"  spawn(pnpm, [...first, \"install\", ...flags], { stdio: \"inherit\" }).on(\"exit\", (code) => {",
		"    for (const path of missing) console.error(\"Six did not download \" + path);",
		"    for (const name of [\".modules.yaml\", \".pnpm-workspace-state-v1.json\"]) rmSync(\"node_modules/\" + name, { force: true });",
		"    // pnpm 11 and 12 link this one into their store, which goes away.",
		"    for (const link of members.map((path) => path + \"/node_modules/.bin/node\")) {",
		"      if (!lstatSync(link, { throwIfNoEntry: false })?.isSymbolicLink()) continue;",
		"      rmSync(link);",
		"      writeFileSync(link, wrapper, { mode: 0o755 });",
		"    }",
		"    process.exit(code ?? 1);",
		"  });",
		"});",
		"",
	],
	"\n",
)
