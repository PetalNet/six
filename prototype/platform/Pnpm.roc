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

		## A file with the hashes that package.json and the lockfile lack, which
		## `six pin FILE` writes, or empty. They are pnpm's own, if
		## `packageManager` has none, those of GitHub archives, if pnpm 9 or 10
		## wrote the lockfile, and those of git repositories elsewhere.
		pins : Str,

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

		## The members where `Pnpm.workspace` runs the scripts of packages.
		chosen : List(Str),

		## Runs a script that `Pnpm.workspace` lists, given a directory.
		listed : (Str, Script -> Build(Build.Built)),
	}

	## Runs `pnpm` with `args` in a member's directory, or in the root for `.`.
	## Its outputs are `log`, which holds what pnpm printed, and `files`, a
	## directory with those of the paths in `outputs` that exist afterwards.
	## `sources` adds files that only this command reads, relative to the root,
	## and `inputs` adds what other builds made. Commands share one read-only
	## install. `Copied` gives this one its own, for tools such as `elm-pages`
	## that write inside packages.
	Command : { name : Str, group : Str, member : Str, args : List(Str), modules : [Shared, Copied], sources : List(Str), inputs : List(Build.Input), outputs : List(Str) }

	## What a script reads and writes. Six runs those in `needs` first, and
	## shows it what they wrote. `reads` lists files outside the packages, and
	## `writes` the paths to keep, relative to where the script runs.
	Options := {
		needs : List(Script) ?? [],
		reads : List(Str) ?? [],
		writes : List(Str) ?? [],

		## What other builds made for it.
		inputs : Build(List(Build.Input)) ?? Build.ready([]),

		## As in `Command`.
		modules : [Shared, Copied] ?? Shared,
	}

	## Runs `pnpm` with `args`. `six build NAME` runs it by its name.
	Script := { name : Str, args : List(Str), options : Options }

	## A script in package.json.
	script : Str, Options -> Script
	script = |name, options| command(name, ["run", name], options)

	## Any other pnpm command, such as `["exec", "tsc"]` or a script with
	## arguments, under a name of its own.
	command : Str, List(Str), Options -> Script
	command = |name, args, options| { name, args, options }

	Given : { env : List(Build.Env), inputs : List(Build.Input) }

	Config := {
		node : Build(Str),

		## Where the workspace is: this checkout, or an archive of another
		## repository that `Build.fetch` unpacks. `pins` stays in this checkout.
		source : [Checkout, Fetched(Build(Build.Built))] ?? Checkout,

		## The scripts of the root package.
		root : List(Script) ?? [],

		## Scripts that run in every package that has them, after all of those
		## in the packages that it uses.
		each_package : List(Script) ?? [],

		## Runs those scripts only in these packages and the ones they use,
		## given their directories. `six build slide` builds `apps/slide`.
		only : List(Str) ?? [],

		## Files outside the packages that every script sees.
		reads : List(Str) ?? [],

		## These four are as in `Spec`.
		config : List(Str) ?? ["pnpm-workspace.yaml"],
		pins : Str ?? "",
		env : List(Build.Env) ?? [],

		## What the packages' own install scripts can use. For one that would
		## download a native module, that is a variable that names an input with
		## a module that Six built.
		install_scripts : Build(Given) ?? Build.ready({ env: [], inputs: [] }),

		## Servers besides npm's registry that packages come from.
		origins : List(Str) ?? [],
	}

	## A plan that runs the scripts of a workspace. `six build NAME` runs one of
	## them wherever it is listed, or all those of a package in `only`, and `six build` runs them all.
	workspace : Config -> List(Build(Build.Built))
	workspace = |config| scripts_of(config)

	## Installs the packages that pnpm-lock.yaml pins. Those from servers other
	## than npm's registry need `with_origins`, such as
	## `.with_origins(["https://npm.jsr.io"])`. From version 10, pnpm runs
	## the install scripts of the packages that the workspace allows, without a
	## network. The workspace's own hooks, such as `prepare`, do not run.
	install : Spec -> Build(Workspace)
	install = |spec| spec.node.and_then(|toolchain| fetch_and_describe(spec, { env: [], inputs: [] }, { root: [], each_package: [], only: [], source: Checkout }, toolchain)).with_origins([npm])

	## Runs the build scripts of a member, after those of the members it uses.
	## The output `files` holds what they wrote, relative to the member.
	build : Workspace, Str -> Build(Build.Built)
	build = |self, member| (self.build)(member)

	## Runs a command that sees the members its own member uses, or all of them
	## in the root, each with its built files.
	run : Workspace, Command -> Build(Build.Built)
	run = |self, wanted| (self.run)(wanted)
}

fetch_and_describe : Pnpm.Spec, Pnpm.Given, Tasks, Str -> Build(Pnpm.Workspace)
fetch_and_describe = |spec, given, planned, toolchain| writable(spec, planned.source, toolchain).and_then(
	|source| {
		tasks = { ..planned, source }
		read = |path| match source {
			Checkout => Build.read_source(under(spec.root, path), |text| Ok(text))
			Fetched(copy) => Build.read(copy, "files/${path}", |text| Ok(text))
		}
		Build.all([
			read("pnpm-lock.yaml"),
			read("package.json"),
			Build.all(spec.config.keep_if(|path| path == ".npmrc" or path == "pnpm-workspace.yaml").map(read)).map(|texts| Str.join_with(texts, "\n")),
			if (spec.pins == "") Build.ready("") else Build.read_source(spec.pins, |text| Ok(text)),
			Build.task("${spec.name}:node", "pnpm", Capture({ toolchain, argv: [node_path, "-p", "process.arch + ' ' + (process.report.getReport().header.glibcVersionRuntime ? 'glibc' : 'musl') + '\\n' + process.versions.node"], env: [], inputs: [], output: "platform" })).and_then(
				|built| Build.read(built, "platform", |text| Ok(text.trim())),
			),
		]).and_then(
			|texts| match texts {
				[lock, manifest, settings, pins, probed] => {
					sources = { registries: registries(settings), pins: { file: spec.pins, text: pins } }
					(platform_name, version) = match probed.split_first("\n") {
						Ok({ before, after }) => (before, after)
						Err(_) => (probed, "")
					}
					match (read_lock(documents(lock).main, supported(settings, platform_name), version, sources), pinned_pnpm(manifest, documents(lock).tools, platform_name, sources)) {
						(Ok(locked), Ok(pnpm)) => Build.all(
							members_of(locked).map(|path| read("${path}/package.json").map(|text| { path, text, runs: text.contains("\"bin\"") })),
						).and_then(
							|members| match tasks.each_package.find_first(|item| is_script(item) and !members.any(|{ text, .. }| text.contains("\"${item.name}\""))) {
								Ok(item) => Build.fail("each_package lists the script ${item.name}, but no package has it")
								Err(_) => match tasks.only.find_first(|path| !members.any(|member| member.path == path)) {
									Ok(path) => Build.fail("`only` lists ${path}, which is not a package of the workspace")
									Err(_) => Build.ready(describe(spec, given, tasks, toolchain, default_registry(sources), locked, pnpm, members.keep_if(|{ runs, .. }| runs).map(|{ path, .. }| path)))
								}
							},
						)
						(Err(message), _) => Build.fail(message)
						(_, Err(message)) => Build.fail(message)
					}
				}
				_ => Build.fail("the workspace is incomplete")
			},
		)
	},
)

## Actions get a download read-only, but scripts may write beside their sources,
## as they can in a checkout. They get private copies of what a task made.
writable : Pnpm.Spec, [Checkout, Fetched(Build.Built)], Str -> Build([Checkout, Fetched(Build.Built)])
writable = |spec, source, toolchain| match source {
	Checkout => Build.ready(Checkout)
	Fetched(archive) => Build.task(
		"${spec.name}:source",
		"pnpm",
		Run({ toolchain, argv: ["/bin/sh", "-c", "cp -R source /tmp/out/files"], env: base_env, inputs: [Build.artifact(archive, "source", "source")], outputs: [Build.output("files", "files")] }),
	).map(|copy| Fetched(copy))
}

npm = "https://registry.npmjs.org"

## The scripts that `Pnpm.workspace` lists.
Tasks : { root : List(Pnpm.Script), each_package : List(Pnpm.Script), only : List(Str), source : [Checkout, Fetched(Build.Built)] }

scripts_of : Pnpm.Config -> List(Build(Build.Built))
scripts_of = |config| {
	source = match config.source {
		Checkout => Build.ready(Checkout)
		Fetched(archive) => archive.map(|built| Fetched(built))
	}
	spec = {
		name: "//workspace",
		group: "pnpm",
		root: "",
		node: config.node,
		pins: config.pins,
		config: config.config,
		sources: config.reads,
		scripts: [],
		outputs: unique(config.each_package.map(|item| item.options.writes).join()),
		env: config.env,
	}
	installed = source.and_then(
		|found| {
			tasks = { root: config.root, each_package: config.each_package, only: config.only, source: found }
			config.install_scripts.and_then(|given| config.node.and_then(|toolchain| fetch_and_describe(spec, given, tasks, toolchain)))
		},
	)

	# What gives a script its inputs is part of the plan, so that the origins
	# are its own.
	named_as = |name, group, scripts, outputs, choose| Build.target(
		{ name, group, outputs },
		Build.all(scripts.map(|item| [item].concat(needed_by(item))).join().map(|item| item.options.inputs)).and_then(|_| installed.and_then(choose)).with_origins([npm].concat(config.origins)),
	)
	together = |name, builds| Build.all(builds).and_then(|built| Build.group(name, "pnpm", built))
	in_root = config.root.map(|item| named_as("//${item.name}", item.name, [item], ["log", "files"], |self| (self.listed)(".", item)))
	in_packages = config.each_package.map(
		|item| named_as("//each_package:${item.name}", item.name, [item], [], |self| together("//workspace:every:${item.name}", self.chosen.map(|path| (self.listed)(path, item)))),
	)
	by_package = config.only.map(
		|path| named_as("//package:${path}", path.split_on("/").last() ?? path, config.each_package, [], |self| together("//workspace:package:${path}", config.each_package.map(|item| (self.listed)(path, item)))),
	)
	named = in_root.concat(in_packages).concat(by_package)
	[Build.all(named).and_then(|built| Build.group("//workspace", "runtime", built))].concat(named)
}

is_script : Pnpm.Script -> Bool
is_script = |{ name, args, .. }| args == ["run", name]

lists : List(Pnpm.Script), Pnpm.Script -> Bool
lists = |scripts, wanted| scripts.any(|{ name, .. }| name == wanted.name)

## Every script that one needs, itself or through others.
needed_by : Pnpm.Script -> List(Pnpm.Script)
needed_by = |item| {
	var $found = []
	var $next = item.options.needs
	while !$next.is_empty() {
		added = $next.fold([], |new, other| if (lists($found, other) or lists(new, other)) new else new.append(other))
		$found = $found.concat(added)
		$next = added.map(|other| other.options.needs).join()
	}
	$found
}

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else if (path == "." or path == "") root else "${root}/${path}"

## A tarball, and where pnpm finds it under `.six`: in `registry` if npm's is the
## default registry and has it, in `git` if pnpm would clone it, or else in `hosts`.
Tarball : { id : Str, url : Str, path : Str, digest : Build.Digest }

## Each registry with its scope, which is empty for the default one.
Sources : { registries : List({ scope : Str, url : Str }), pins : { file : Str, text : Str } }

## The registries that `.npmrc` and pnpm-workspace.yaml set.
registries : Str -> List({ scope : Str, url : Str })
registries = |settings| {
	lines = settings.replace_each("\r\n", "\n").split_on("\n").map(
		|line| match line.split_first("=") {
			Ok({ before, after }) if before.trim() == "registry" => [{ scope: "", url: after }]
			Ok({ before, after }) if before.trim().ends_with(":registry") => [{ scope: before.trim().drop_suffix(":registry"), url: after }]
			_ => []
		},
	).join()
	listed = entries(settings, "registries").map(
		|{ key, .. }| match key.split_first(": ") {
			Ok({ before, after }) => [{ scope: if (unquote(before) == "default") "" else unquote(before), url: after }]
			Err(_) => []
		},
	).join()
	lines.concat(listed).map(|{ scope, url }| { scope, url: url.trim().replace_each("\"", "").replace_each("'", "").drop_suffix("/") })
}

## The registry of packages whose scope has none, or empty for npm's.
default_registry : Sources -> Str
default_registry = |sources| sources.registries.keep_if(|{ scope, .. }| scope == "").last().map_ok(|{ url, .. }| url) ?? ""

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

read_lock : Str, List((Str, List(Str))), Str, Sources -> Try(Locked, Str)
read_lock = |text, platforms, node_version, sources| {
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
	found = entries(text, "packages").keep_if(|{ lines, .. }| installs(lines, platforms)).map_try(|{ key, lines }| locate(key, lines, sources))?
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
		# Packages in directories of one repository share its archive.
		tarballs: found.fold(
			{ pins: [], seen: Set.empty() },
			|{ pins, seen }, place| match place {
				Remote(pin) if !seen.contains(pin.path) => { pins: pins.append(pin), seen: seen.insert(pin.path) }
				_ => { pins, seen }
			},
		).pins,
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

## What pnpm installs packages for: a platform, such as `x64 musl`, or those that
## `supportedArchitectures` in pnpm-workspace.yaml lists for a field.
supported : Str, Str -> List((Str, List(Str)))
supported = |settings, platform_name| {
	listed = entries(settings, "supportedArchitectures")
	cpu = platform_name.split_first(" ").map_ok(|{ before, .. }| before) ?? ""
	libc = platform_name.split_first(" ").map_ok(|{ after, .. }| after) ?? ""
	[("os", "linux"), ("cpu", cpu), ("libc", libc)].map(
		|(field, ours)| match listed.find_first(|{ key, .. }| key == field) {
			Ok({ lines, .. }) => (field, lines.map(|line| unquote(line.drop_prefix("- ").replace_each("\"", "'"))).map(|name| if (name == "current") ours else name))
			Err(_) => (field, [ours])
		},
	)
}

## Whether a package is for one of the platforms. pnpm skips the others.
installs : List(Str), List((Str, List(Str))) -> Bool
installs = |lines, platforms| platforms.all(
	|(field, wanted)| match lines.find_first(|line| line.starts_with("${field}: [")) {
		Err(_) => Bool.True
		Ok(line) => {
			listed = line.drop_prefix("${field}: [").drop_suffix("]").split_on(",").map(|name| unquote(name.trim()))
			listed.contains("any") or wanted.any(|ours| listed.contains(ours) or (listed.all(|name| name.starts_with("!")) and !listed.contains("!${ours}")))
		}
	},
)

## Where a package comes from: a server, a path in the workspace, or a
## release of Node, which `devEngines.runtime` makes a dependency.
Place : [Remote(Tarball), Local(Str), Runtime(Str)]

locate : Str, List(Str), Sources -> Try(Place, Str)
locate = |id, lines, sources| if id.starts_with("node@runtime:") {
	Ok(Runtime(id.drop_prefix("node@runtime:")))
} else {
	resolution = lines.find_first(|line| line.starts_with("resolution: {")) ?? ""
	fields = resolution.drop_prefix("resolution: {").drop_suffix("}").split_on(", ")
	field = |key| fields.find_first(|text| text.starts_with("${key}: ")).map_ok(|text| unquote(text.drop_prefix("${key}: ")))
	sha512 = (field("integrity") ?? "").starts_with("sha512-")
	match (field("directory"), field("tarball"), id.split_last("@")) {
		(Ok(directory), _, _) => local_path(id, directory)
		(_, Ok(file), _) if file.starts_with("file:") and sha512 => local_path(id, file.drop_prefix("file:"))
		_ if field("type") == Ok("git") => {
			commit = field("commit") ?? ""
			match archive(field("repo") ?? "", commit) {
				Ok(url) => remote(id, url, "git/${commit}", "", sources).map_ok(|tarball| Remote(tarball))
				Err(message) => Err("pnpm-lock.yaml: ${id} ${message}")
			}
		}
		(_, Ok(url), _) if url.starts_with("https://") => remote(id, url, "hosts/${url.drop_prefix("https://")}", field("integrity") ?? "", sources).map_ok(|tarball| Remote(tarball))
		(_, Err(_), Ok({ before: package_name, after: version })) => in_registry(package_name, version, field("integrity") ?? "", sources).map_ok(|tarball| Remote(tarball))
		_ => Err("pnpm-lock.yaml: ${id} is not a local path or a tarball with an https URL")
	}
}

## Where the host of a git repository serves a commit as an archive. Most hosts,
## such as Codeberg, SourceHut and others that run Forgejo, share one form.
archive : Str, Str -> Try(Str, Str)
archive = |repo, commit| {
	# Either SCHEME://USER@HOST/PATH or USER@HOST:PATH.
	(scheme, address) = match (repo.split_first("://"), repo.split_first(":")) {
		(Ok({ before, after }), _) => (before, after)
		(_, Ok({ before, after })) => ("ssh", "${before}/${after}")
		_ => ("", "")
	}
	(server, directory) = match address.split_first("/") {
		Ok({ before, after }) => (before.split_last("@").map_ok(|{ after: name, .. }| name) ?? before, after.drop_suffix("/").drop_suffix(".git"))
		Err(_) => ("", "")
	}
	# The port of another protocol is not that of https.
	host = if (scheme == "https") server else server.split_first(":").map_ok(|{ before, .. }| before) ?? server
	if !["https", "http", "ssh", "git"].contains(scheme) or host == "" or directory == "" {
		Err("is in a git repository without an https address: ${repo}")
	} else if commit.count_utf8_bytes() != 40 or !commit.to_utf8().all(|byte| (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)) {
		Err("names no commit")
	} else if host == "github.com" {
		Ok("https://codeload.github.com/${directory}/tar.gz/${commit}")
	} else if host.starts_with("gitlab.") {
		Ok("https://${host}/${directory}/-/archive/${commit}.tar.gz")
	} else if host == "bitbucket.org" {
		Ok("https://bitbucket.org/${directory}/get/${commit}.tar.gz")
	} else {
		Ok("https://${host}/${directory}/archive/${commit}.tar.gz")
	}
}

remote : Str, Str, Str, Str, Sources -> Try(Tarball, Str)
remote = |id, url, path, integrity, { pins, .. }| if integrity.starts_with("sha512-") {
	Ok({ id, url, path, digest: Integrity(integrity) })
} else if pins.file != "" {
	Ok({ id, url, path, digest: Build.pinned(pins, url) })
} else {
	Err("${id} has no SHA-512 integrity. Name a file in the plan's `pins`, such as pnpm.pins, and run `six pin` with it.")
}

in_registry : Str, Str, Str, Sources -> Try(Tarball, Str)
in_registry = |package_name, version, integrity, sources| {
	path = tarball_path(package_name, version)
	scope = package_name.split_first("/").map_ok(|{ before, .. }| before) ?? ""
	url = sources.registries.keep_if(|registry| registry.scope == scope).last().map_ok(|registry| registry.url) ?? default_registry(sources)
	id = "${package_name}@${version}"
	if (url == "") remote(id, "${npm}/${path}", "registry/${path}", integrity, sources) else remote(id, "${url}/${path}", "hosts/${url.drop_prefix("https://")}/${path}", integrity, sources)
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

pinned_pnpm : Str, Str, Str, Sources -> Try(Tool, Str)
pinned_pnpm = |manifest, tools, platform_name, sources| {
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
		Ok({ key, lines }) => match locate(key, lines, sources) {
			Ok(Remote(tarball)) => Ok(tarball)
			_ => Err("")
		}
		Err(_) => Err("")
	}
	if !pin.starts_with("pnpm@") or !["9", "10", "11", "12"].contains(major) {
		Err("package.json must pin pnpm 9, 10, 11 or 12 in packageManager")
	} else if major == "12" {
		# The pnpm package only finds a native executable, which has its own.
		executable = "@pnpm/exe.linux-${platform_name.replace_each(" glibc", "").replace_each(" ", "-")}"
		described = |tarball| { tarball, command: |directory| ["${directory}/pnpm"], flags: newer }
		match locked(executable) {
			Ok(tarball) => Ok(described(tarball))
			# A lockfile lacks them if the workspace sets `pmOnFail: ignore`.
			Err(_) => match in_registry(executable, version, "", sources) {
				Ok(tarball) => Ok(described(tarball))
				Err(_) => Err("pnpm-lock.yaml does not pin ${executable}@${version}. Run `pnpm install` with pnpm ${version} and commit the lockfile. If the workspace sets `pmOnFail: ignore`, name a file in the plan's `pins` instead, such as pnpm.pins, and run `six pin` with it.")
			}
		}
	} else {
		described = |tarball| {
			tarball,
			command: |directory| [node_path, "${directory}/bin/pnpm.cjs"],
			flags: match major {
				"9" => ["--ignore-scripts"]
				"10" => [allowed_only]
				_ => newer
			},
		}
		match locked("pnpm") {
			Ok(tarball) if hash == "" => Ok(described(tarball))
			_ => match in_registry("pnpm", version, if (hash == "") "" else "sha512-", sources) {
				Ok(tarball) if hash != "" => Ok(described({ ..tarball, digest: Sha512(hash) }))
				Ok(tarball) => Ok(described(tarball))
				Err(_) => Err("package.json pins ${pin} without a hash. Run `corepack use ${pin}`, or name a file in the plan's `pins`, such as pnpm.pins, and run `six pin` with it.")
			}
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
download = |{ id, url, digest, .. }, unpack| Build.fetch({ name: "//npm:${id}", group: "pnpm", url, digest, unpack })

## `registry` is the default one, or empty for npm's. `running` holds the members
## that may declare executables.
describe : Pnpm.Spec, Pnpm.Given, Tasks, Str, Str, Locked, Tool, List(Str) -> Pnpm.Workspace
describe = |spec, given, tasks, toolchain, registry, locked, pinned, running| {
	{ importers, tarballs, local } = locked
	pnpm_tool = download(pinned.tarball, TarGz({ strip: 1 }))
	members = members_of(locked)
	modules = |path| under(path, "node_modules")
	take = |path, exclude| match tasks.source {
		Checkout => Build.source_without(under(spec.root, path), path, exclude)
		Fetched(copy) => Build.artifact(copy, "files/${path}", path)
	}
	checkout = |paths| paths.map(|path| take(path, []))
	manifests = ["package.json"].concat(spec.config)

	## A directory without what a local install or build may have left there.
	clean = |path, extra| {
		holds = members.keep_if(|member| member.starts_with("${path}/")).map(|member| member.drop_prefix("${path}/"))
		built = |member| ["node_modules"].concat(if (members.contains(under(path, member))) spec.outputs else []).map(|name| under(member, name))
		take(path, [""].concat(holds).map(built).join().concat(extra))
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
						argv: [node_path, ".six/install.mjs", Str.join_with(importers.map(|{ path, .. }| path), "\n"), if (registry == "") "http://127.0.0.1:4873/" else "${registry}/"].concat((pinned.command)(".six/pnpm")).concat(pinned.flags),
						env: base_env.append({ name: "CI", value: "true" }).concat(given.env),
						inputs: checkout(
							manifests.append("pnpm-lock.yaml").concat(members.map(|path| "${path}/package.json")).drop_if(|path| covers(install_local, path)),
						).concat(install_local.map(|path| clean(path, []))).concat(bins).concat(
							tarballs.map_with_index(|{ path, .. }, i| Build.artifact(fetched.get(i) ?? pnpm, "source", ".six/${path}")),
						).concat([Build.artifact(pnpm, "source", ".six/pnpm"), Build.text(install_script, ".six/install.mjs")]).concat(if (tarballs.any(|{ path, .. }| path.starts_with("git/"))) [Build.text(git_script, ".six/bin/git")] else []).concat(given.inputs),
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

	## What a script finds in the workspace: the members in `visible`, and in
	## `ready` the files that other scripts wrote.
	scene = |installed, pnpm, stored, sources, visible, ready| {
		stated = unique(manifests.concat(spec.sources).concat(sources))
		linked = importers.keep_if(|{ path, .. }| path == "." or visible.contains(path)).map(|{ locals, .. }| locals).join()
		others = outermost(linked).drop_if(|path| covers(stated, path))
		checkout(stated).concat(visible.map(member_source)).concat(others.map(|path| clean(path, []))).concat(["."].concat(visible).map(|path| Build.artifact(installed, modules(path), stored(path)))).concat(
			ready,
		).concat([
			Build.artifact(pnpm, "source", "node_modules/.six/pnpm"),
			Build.text("#!/bin/sh\nexec ${Str.join_with((pinned.command)(Build.input_path("node_modules/.six/pnpm")), " ")} \"\$@\"\n", "node_modules/.six/bin/pnpm"),
		])
	}

	aside = |path| ".six/modules/${modules(path)}"
	copy = |path| {
		to = Build.quoted(Build.input_path(modules(path)))
		"mkdir -p ${to} && cp -a ${Build.quoted(Build.input_path(aside(path)))}/. ${to}"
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
					argv: ["/bin/sh", "-c", Build.keeping((if (copied) ["."].concat(visible).map(copy) else []).concat(commands)), "six"].concat(outputs),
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

	built_in = |paths| paths.map(|path| Build.overlay({ producer: build_name(path) }, "files", path))
	build_one = |path| {
		used = reaches(path).drop_if(|other| other == path)
		script(build_name(path), "pnpm", path, spec.scripts.map(|name| "pnpm run --if-present ${Build.quoted(name)}"), Bool.False, [], [], spec.outputs, used.append(path), built_in(used))
	}
	build = |path| if !members.contains(path) {
		Build.fail("${path} is not a member of the workspace")
	} else {
		Build.all(reaches(path).drop_if(|other| other == path).append(path).map(build_one)).map(|_| { producer: build_name(path) })
	}
	run = |command| {
		seen = if (command.member == ".") members else reaches(command.member).drop_if(|other| other == command.member).append(command.member)
		Build.all(seen.map(build)).and_then(
			|_| script(command.name, command.group, command.member, ["pnpm ${Str.join_with(command.args.map(Build.quoted), " ")}"], command.modules == Copied, command.sources, command.inputs, command.outputs, seen, built_in(seen)),
		)
	}

	chosen = if (tasks.only.is_empty()) members else unique(tasks.only.map(|path| reaches(path).append(path)).join())

	step_name = |{ path, item }| "${spec.name}/${path}:run:${item.name}"

	## What a step wrote, where it wrote it. The root's own directory cannot be
	## an input, so its files are inputs one path at a time.
	wrote = |step| {
		built = { producer: step_name(step) }
		if (step.path == ".") step.item.options.writes.map(|path| Build.artifact(built, "files/${path}", path)) else [Build.overlay(built, "files", step.path)]
	}

	## The steps whose files a step sees.
	sees = |{ path, item }| if path == "." {
		needed_by(item).map(|other| if (lists(tasks.root, other)) [{ path, item: other }] else chosen.map(|member| { path: member, item: other })).join()
	} else {
		reaches(path).drop_if(|other| other == path).map(|used| tasks.each_package.map(|other| { path: used, item: other })).join().concat(needed_by(item).map(|other| { path, item: other }))
	}
	run_step = |step| {
		visible = if (step.path == ".") members else reaches(step.path).drop_if(|other| other == step.path).append(step.path)
		words = Str.join_with(step.item.args.map(Build.quoted), " ")
		line = if (step.path != "." and is_script(step.item)) "pnpm run --if-present ${Build.quoted(step.item.name)}" else "pnpm ${words}"
		{ reads, writes, inputs, modules: wanted, .. } = step.item.options
		inputs.and_then(|others| script(step_name(step), "pnpm", step.path, [line], wanted == Copied, reads, others, writes, visible, sees(step).map(wrote).join()))
	}
	listed = |path, item| {
		allowed = if (path == ".") tasks.root.concat(tasks.each_package) else tasks.each_package
		match needed_by(item).find_first(|other| !lists(allowed, other)) {
			Ok(other) => Build.fail("the script ${item.name} needs ${other.name}, which the workspace does not list ${if (path == ".") "in root or each_package" else "in each_package"}")
			Err(_) => {
				var $steps = [{ path, item }]
				var $next = $steps
				while !$next.is_empty() {
					names = $steps.map(step_name)
					added = $next.map(sees).join().fold([], |new, step| if (names.contains(step_name(step)) or new.map(step_name).contains(step_name(step))) new else new.append(step))
					$steps = $steps.concat(added)
					$next = added
				}
				Build.all($steps.map(run_step)).map(|_| { producer: step_name({ path, item }) })
			}
		}
	}
	{ members, chosen, build, run, listed }
}

links_of : List(Importer), Str -> List(Str)
links_of = |importers, path| importers.find_first(|importer| importer.path == path).map_ok(|importer| importer.links) ?? []

node_path = "/usr/local/bin/node"

base_env = [
	{ name: "HOME", value: "/tmp" },
	{ name: "PATH", value: "${Build.input_path("node_modules/.six/bin")}:/usr/local/bin:/usr/bin:/bin" },
]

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

## Stands in for git when pnpm fetches a commit, with the archive that Six
## downloaded. A commit names its files, whichever repository it is in.
git_script : Str
git_script = Str.join_with(
	[
		"#!/bin/sh",
		"case \"\$1 \$2\" in",
		"  clone\\ *) for directory; do :; done; mkdir -p \"\$directory/.git\" ;;",
		"  init\\ *) mkdir -p .git ;;",
		"  remote\\ add | fetch\\ --depth) ;;",
		"  checkout\\ *) tar -xzf \"\${0%/*}/../git/\$2\" --strip-components=1 && echo \"\$2\" >.git/HEAD ;;",
		"  rev-parse\\ HEAD) cat .git/HEAD ;;",
		"  config\\ --*) exit 1 ;;",
		"  *) echo \"Six gives pnpm an archive of the commit, not a repository, so it cannot run: git \$*\" >&2; exit 128 ;;",
		"esac",
		"",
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
		"import { createHash, generateKeyPairSync, sign } from \"node:crypto\";",
		"import { createReadStream, existsSync, lstatSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from \"node:fs\";",
		"import { createServer } from \"node:http\";",
		"import { createServer as createSecureServer } from \"node:https\";",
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
		"const send = (path, url, response) => {",
		"  if (statSync(path, { throwIfNoEntry: false })?.isFile()) return createReadStream(path).pipe(response);",
		"  missing.push(url);",
		"  response.writeHead(404).end();",
		"};",
		"const server = createServer((request, response) => {",
		"  const { pathname } = new URL(request.url, \"http://127.0.0.1\");",
		"  send(\".six/registry\" + decodeURIComponent(pathname), pathname, response);",
		"});",
		"const [pnpm, ...first] = process.argv.slice(4);",
		"const flags = [\"--frozen-lockfile\", \"--config.save=false\", \"--store-dir\", \"/tmp/store\", \"--registry\", process.argv[3], \"--reporter\", \"append-only\"];",
		"if (existsSync(\".six/hosts\")) {",
		"  // The lockfile names other servers by URL. pnpm reaches them through this",
		"  // proxy, which has their files and a certificate made on the spot.",
		"  const der = (tag, ...parts) => {",
		"    const body = Buffer.concat(parts);",
		"    return Buffer.concat([Buffer.from(body.length < 128 ? [tag, body.length] : [tag, 130, body.length >> 8, body.length & 255]), body]);",
		"  };",
		"  const { privateKey, publicKey } = generateKeyPairSync(\"ec\", { namedCurve: \"P-256\" });",
		"  const algorithm = Buffer.from(\"300a06082a8648ce3d040302\", \"hex\");",
		"  const dates = der(0x30, der(0x17, Buffer.from(\"200101000000Z\")), der(0x17, Buffer.from(\"491231235959Z\")));",
		"  const subject = der(0x30, der(0x31, der(0x30, Buffer.from(\"0603550403\", \"hex\"), der(0x0c, Buffer.from(\"six\")))));",
		"  const body = der(0x30, der(0xa0, der(2, Buffer.from([2]))), der(2, Buffer.from([1])), algorithm, der(0x30), dates, subject, publicKey.export({ type: \"spki\", format: \"der\" }));",
		"  const signed = der(0x30, body, algorithm, der(3, Buffer.from([0]), sign(\"sha256\", body, privateKey)));",
		"  const cert = \"-----BEGIN CERTIFICATE-----\\n\" + signed.toString(\"base64\") + \"\\n-----END CERTIFICATE-----\\n\";",
		"  const hosts = createSecureServer({ key: privateKey.export({ type: \"pkcs8\", format: \"pem\" }), cert }, (request, response) => {",
		"    const url = request.headers.host + request.url;",
		"    send(\".six/hosts/\" + url, \"https://\" + url, response);",
		"  });",
		"  server.on(\"connect\", ({ url }, socket) => {",
		"    socket.on(\"error\", () => {}).write(\"HTTP/1.1 200 OK\\r\\n\\r\\n\");",
		"    // pnpm 11 also asks for a tunnel to the registry, which has no TLS.",
		"    (url === \"127.0.0.1:4873\" ? server : hosts).emit(\"connection\", socket);",
		"  });",
		"  flags.push(\"--config.https-proxy=http://127.0.0.1:4873\", \"--config.strict-ssl=false\");",
		"  if (parseInt(JSON.parse(readFileSync(\".six/pnpm/package.json\", \"utf8\")).version) > 10) {",
		"    // Otherwise they ask each registry whether it has these URLs.",
		"    flags.push(\"--config.trust-lockfile=true\");",
		"  } else {",
		"    // pnpm 9 and 10 start TLS in a tunnel that is already open. If the reply",
		"    // is there before the request gets its socket, Node 22.24, 24.24 and",
		"    // 26.15 take it for stray data and hang up. They only look at real",
		"    // sockets, so TLS gets a plain stream over this one.",
		"    writeFileSync(\".six/tunnel.cjs\", `",
		"      const tls = require(\"node:tls\"), { Duplex } = require(\"node:stream\"), { connect } = tls;",
		"      const plain = (socket) => {",
		"        const stream = new Duplex({",
		"          read: () => socket.resume(),",
		"          write: (bytes, encoding, done) => socket.write(bytes, encoding, done),",
		"          final: (done) => socket.end(done),",
		"          destroy: (error, done) => { socket.destroy(); done(error); },",
		"        });",
		"        socket.on(\"data\", (bytes) => stream.push(bytes) || socket.pause()).on(\"end\", () => stream.push(null));",
		"        socket.on(\"error\", (error) => stream.destroy(error)).on(\"close\", () => stream.destroy());",
		"        return stream;",
		"      };",
		"      tls.connect = (options, ...rest) => connect(options?.socket ? { ...options, socket: plain(options.socket) } : options, ...rest);",
		"    `);",
		"    first.unshift(\"--require\", process.cwd() + \"/.six/tunnel.cjs\");",
		"  }",
		"}",
		"process.env.PATH = process.cwd() + \"/.six/bin:\" + process.env.PATH;",
		"server.listen(4873, \"127.0.0.1\", () => {",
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
