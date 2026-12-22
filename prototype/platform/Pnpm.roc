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

		## The toolchain lock that supplies Node, such as `node.lock`.
		node : Str,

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
	## `sources` adds files that only this command reads, relative to the root.
	Command : { name : Str, group : Str, member : Str, args : List(Str), sources : List(Str), outputs : List(Str) }

	## Installs the packages that pnpm-lock.yaml pins, without install scripts.
	workspace : Spec -> Build(Workspace)
	workspace = |spec| Build.all([
		Build.read_source(under(spec.root, "pnpm-lock.yaml"), |text| Ok(text)),
		Build.read_source(under(spec.root, "package.json"), |text| Ok(text)),
		Build.task("${spec.name}:libc", "pnpm", Capture({ toolchain: spec.node, argv: [node_path, "-p", "process.report.getReport().header.glibcVersionRuntime ? 'glibc' : 'musl'"], env: [], inputs: [], output: "libc" })).and_then(
			|built| Build.read(built, "libc", |text| Ok(text.trim())),
		),
	]).and_then(
		|texts| match texts {
			[lock, manifest, libc] => match (read_lock(lock, libc), pinned_pnpm(manifest, spec.integrity)) {
				(Ok(locked), Ok(pnpm)) => Build.ready(describe(spec, locked, pnpm))
				(Err(message), _) => Build.fail(message)
				(_, Err(message)) => Build.fail(message)
			}
			_ => Build.fail("the workspace is incomplete")
		},
	).with_origins([npm])

	## Runs the build scripts of a member, after those of the members it uses.
	## The output `files` holds what they wrote, relative to the member.
	build : Workspace, Str -> Build(Build.Built)
	build = |self, member| (self.build)(member)

	## Runs a command that sees the members its own member uses, or all of them
	## in the root, each with its built files.
	run : Workspace, Command -> Build(Build.Built)
	run = |self, command| (self.run)(command)
}

npm = "https://registry.npmjs.org"

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else if (path == "." or path == "") root else "${root}/${path}"

## A tarball in npm's registry. `path` is where the registry serves it.
Tarball : { id : Str, path : Str, digest : Build.Digest }

## An importer's directory, and those of the workspace members it links.
Importer : { path : Str, links : List(Str) }

Locked : { importers : List(Importer), tarballs : List(Tarball) }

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

read_lock : Str, Str -> Try(Locked, Str)
read_lock = |text, libc| {
	if !text.starts_with("lockfileVersion: '9.0'") {
		return Err("pnpm-lock.yaml does not have version 9.0, which pnpm 9 and 10 write")
	}
	listed = entries(text, "importers")
	paths = listed.map(|{ key, .. }| key)
	importers = listed.map_try(
		|{ key, lines }| {
			links = lines.keep_if(|line| line.starts_with("version: link:")).map(|line| resolve(key, line.drop_prefix("version: link:")))
			match links.find_first(|link| !paths.contains(link)) {
				Ok(link) => Err("${key} links ${link}, which is not a member of the workspace")
				Err(_) => Ok({ path: key, links })
			}
		},
	)?
	tarballs = entries(text, "packages").keep_if(|{ lines, .. }| installs(lines, libc)).map_try(|{ key, lines }| tarball(key, lines))?
	Ok({ importers, tarballs })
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

## Whether a package is for this platform. pnpm skips the others.
installs : List(Str), Str -> Bool
installs = |lines, libc| [("os", "linux"), ("cpu", "x64"), ("libc", libc)].all(
	|(field, ours)| match lines.find_first(|line| line.starts_with("${field}: [")) {
		Err(_) => Bool.True
		Ok(line) => {
			listed = line.drop_prefix("${field}: [").drop_suffix("]").split_on(",").map(|name| unquote(name.trim()))
			listed.contains(ours) or listed.contains("any") or (listed.all(|name| name.starts_with("!")) and !listed.contains("!${ours}"))
		}
	},
)

tarball : Str, List(Str) -> Try(Tarball, Str)
tarball = |id, lines| {
	resolution = lines.find_first(|line| line.starts_with("resolution: {")) ?? ""
	fields = resolution.drop_prefix("resolution: {").drop_suffix("}").split_on(", ")
	match (fields, id.split_last("@")) {
		([only], Ok({ before: package_name, after: version })) if only.starts_with("integrity: sha512-") => Ok({
			id,
			path: tarball_path(package_name, version),
			digest: Integrity(only.drop_prefix("integrity: ")),
		})
		_ => Err("pnpm-lock.yaml: ${id} is not a tarball from npm's registry with a SHA-512 integrity")
	}
}

tarball_path : Str, Str -> Str
tarball_path = |package_name, version| {
	file = package_name.split_last("/").map_ok(|{ after, .. }| after) ?? package_name
	"${package_name}/-/${file}-${version}.tgz"
}

pinned_pnpm : Str, Str -> Try(Tarball, Str)
pinned_pnpm = |manifest, integrity| {
	parsed : Try({ packageManager : Str }, _)
	parsed = Json.parse(manifest)
	pin = match parsed {
		Ok({ packageManager }) => packageManager
		Err(_) => ""
	}
	(version, hash) = match pin.drop_prefix("pnpm@").split_first("+sha512.") {
		Ok({ before, after }) => (before, after)
		Err(_) => (pin.drop_prefix("pnpm@"), "")
	}
	if !(pin.starts_with("pnpm@9.") or pin.starts_with("pnpm@10.")) {
		Err("package.json must pin pnpm 9 or 10 in packageManager")
	} else if hash != "" {
		Ok({ id: "pnpm@${version}", path: tarball_path("pnpm", version), digest: Sha512(hash) })
	} else if integrity != "" {
		Ok({ id: "pnpm@${version}", path: tarball_path("pnpm", version), digest: Integrity(integrity) })
	} else {
		Err("package.json pins ${pin} without a hash; run `corepack use ${pin}`, or give its integrity in the plan")
	}
}

download : Tarball, Build.Unpack -> Build(Build.Built)
download = |{ id, path, digest }, unpack| Build.fetch({ name: "//npm:${id}", group: "pnpm", url: "${npm}/${path}", digest, unpack })

describe : Pnpm.Spec, Locked, Tarball -> Pnpm.Workspace
describe = |spec, { importers, tarballs }, pinned| {
	pnpm_tool = download(pinned, TarGz({ strip: 1 }))
	members = importers.map(|{ path, .. }| path).drop_if(|path| path == ".")
	modules = |path| under(path, "node_modules")
	manifests = ["package.json"].concat(spec.config).map(|path| Build.source(under(spec.root, path), path))

	install = Build.all(tarballs.map(|pin| download(pin, File))).and_then(
		|fetched| pnpm_tool.and_then(
			|pnpm| Build.task(
				"${spec.name}:install",
				"pnpm",
				Run({
					toolchain: spec.node,
					argv: [node_path, ".six/install.mjs"],
					env: base_env.append({ name: "CI", value: "true" }),
					inputs: manifests.append(Build.source(under(spec.root, "pnpm-lock.yaml"), "pnpm-lock.yaml")).concat(
						members.map(|path| Build.source(under(spec.root, "${path}/package.json"), "${path}/package.json")),
					).concat(
						tarballs.map_with_index(|{ path, .. }, i| Build.artifact(fetched.get(i) ?? pnpm, "source", ".six/registry/${path}")),
					).concat([Build.artifact(pnpm, "source", ".six/pnpm"), Build.text(install_script, ".six/install.mjs")]),
					outputs: importers.map(|{ path, .. }| Build.tree(modules(path), modules(path))),
				}),
			),
		),
	)

	## Every member that `path` links, directly or through others.
	reaches = |path| {
		var $found = []
		var $next = links_of(importers, path)
		while !$next.is_empty() {
			new = $next.drop_if(|link| $found.contains(link) or link == ".")
			unique = new.fold([], |kept, link| if (kept.contains(link)) kept else kept.append(link))
			$found = $found.concat(unique)
			$next = unique.map(|link| links_of(importers, link)).join()
		}
		$found
	}

	build_name = |path| "${spec.name}/${path}:build"

	## What a script finds in the workspace: the members in `visible`, with the
	## built files of those in `ready`.
	scene = |installed, pnpm, sources, visible, ready| manifests.concat(spec.sources.concat(sources).map(|path| Build.source(under(spec.root, path), path))).concat(
		visible.map(
			|path| {
				nested = members.keep_if(|other| other.starts_with("${path}/")).map(|other| other.drop_prefix("${path}/"))
				Build.source_without(under(spec.root, path), path, ["node_modules"].concat(spec.outputs).concat(nested))
			},
		),
	).concat(["."].concat(visible).map(|path| Build.artifact(installed, modules(path), modules(path)))).concat(
		ready.map(|path| Build.overlay({ producer: build_name(path) }, "files", path)),
	).concat([
		Build.artifact(pnpm, "source", "node_modules/.six/pnpm"),
		Build.text("#!/bin/sh\nexec ${node_path} ${Build.input_path("node_modules/.six/pnpm/bin/pnpm.cjs")} \"\$@\"\n", "node_modules/.six/bin/pnpm"),
	])

	script = |name, group, path, commands, sources, outputs, visible, ready| install.and_then(
		|installed| pnpm_tool.and_then(
			|pnpm| Build.task(
				name,
				group,
				RunIn({
					directory: if (path == ".") "" else path,
					stdout: "log",
					toolchain: spec.node,
					argv: ["/bin/sh", "-c", collect(commands), "six"].concat(outputs),
					env: base_env.concat([
						{ name: "npm_config_verify_deps_before_run", value: "false" },
						{ name: "pnpm_config_verify_deps_before_run", value: "false" },
					]).concat(spec.env),
					inputs: scene(installed, pnpm, sources, visible, ready),
					outputs: [Build.output("files", "files")],
				}),
			),
		),
	)

	build_one = |path| {
		used = reaches(path).drop_if(|other| other == path)
		script(build_name(path), "pnpm", path, spec.scripts.map(|name| "pnpm run --if-present ${quote(name)}"), [], spec.outputs, used.append(path), used)
	}
	build = |path| if !members.contains(path) {
		Build.fail("${path} is not a member of the workspace")
	} else {
		Build.all(reaches(path).drop_if(|other| other == path).append(path).map(build_one)).map(|_| { producer: build_name(path) })
	}
	run = |command| {
		seen = if (command.member == ".") members else reaches(command.member).drop_if(|other| other == command.member).append(command.member)
		Build.all(seen.map(build)).and_then(
			|_| script(command.name, command.group, command.member, ["pnpm ${Str.join_with(command.args.map(quote), " ")}"], command.sources, command.outputs, seen, seen),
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

## Serves the downloaded tarballs to pnpm on this sandbox's own loopback, then
## drops the files where pnpm records the time of the install.
install_script : Str
install_script = Str.join_with(
	[
		"import { spawn } from \"node:child_process\";",
		"import { createReadStream, existsSync, rmSync } from \"node:fs\";",
		"import { createServer } from \"node:http\";",
		"const missing = [];",
		"createServer((request, response) => {",
		"  const path = \".six/registry\" + decodeURIComponent(request.url);",
		"  if (path.endsWith(\".tgz\") && existsSync(path)) return createReadStream(path).pipe(response);",
		"  missing.push(request.url);",
		"  response.writeHead(404).end();",
		"}).listen(4873, \"127.0.0.1\", () => {",
		"  const pnpm = [\".six/pnpm/bin/pnpm.cjs\", \"install\", \"--frozen-lockfile\", \"--ignore-scripts\"];",
		"  const flags = [\"--store-dir\", \"/tmp/store\", \"--registry\", \"http://127.0.0.1:4873/\", \"--reporter\", \"append-only\"];",
		"  spawn(process.execPath, [...pnpm, ...flags], { stdio: \"inherit\" }).on(\"exit\", (code) => {",
		"    for (const path of missing) console.error(\"Six did not download \" + path);",
		"    for (const name of [\".modules.yaml\", \".pnpm-workspace-state-v1.json\"]) rmSync(\"node_modules/\" + name, { force: true });",
		"    process.exit(code ?? 1);",
		"  });",
		"});",
		"",
	],
	"\n",
)
