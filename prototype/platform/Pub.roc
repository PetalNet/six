import Build
import Node

## Runs a Dart project's tools as cached actions, with the packages that its
## pubspec.lock pins. Six downloads and verifies them, and the real
## `dart pub get --offline` resolves them in the sandbox.
Pub := [].{
	Spec : {
		## Prefixes the names of the tasks.
		name : Str,

		## The directory of pubspec.lock, or empty for the plan's own.
		root : Str,

		## The toolchain that supplies Dart, such as `Pub.dart` returns.
		sdk : Build(Str),

		## Files and directories that every command reads: the pubspec.yaml of
		## each workspace member, and the packages that `path:` names. All
		## paths are relative to the plan.
		sources : List(Str),
	}

	Workspace : { run : (Command -> Build(Build.Built)) }

	## Runs `argv`, such as `["dart", "test"]`, in `directory`. Its outputs are `log`, which
	## holds what the command printed, and `files`, a directory with those of
	## the paths in `outputs` that exist afterwards. `sources` adds files that
	## only this command reads, and `inputs` adds what other builds made.
	Command : { name : Str, group : Str, directory : Str, argv : List(Str), sources : List(Str), inputs : List(Build.Input), outputs : List(Str) }

	## A Dart SDK for Linux, given the SHA-256 of its Debian packages. Google
	## publishes them in the `.deb.intoto.jsonl` file beside each package.
	dart : { version : Str, amd64 : Str, arm64 : Str } -> Build(Str)
	dart = |{ version, amd64, arm64 }| {
		line = |sum, cpu| "${sum} https://storage.googleapis.com/dart-archive/channels/stable/release/${version}/linux_packages/dart_${version}-1_${cpu}.deb\n"
		Node.glibc({ x64: line(amd64, "amd64"), arm64: line(arm64, "arm64") })
	}

	## The hosted packages that pubspec.lock pins, ready for commands to use.
	workspace : Spec -> Build(Workspace)
	workspace = |spec| Build.all([spec.sdk, Build.read_source(under(spec.root, "pubspec.lock"), |text| Ok(text))]).and_then(
		|texts| match texts {
			[toolchain, lock] => match read_lock(lock) {
				Err(message) => Build.fail("${under(spec.root, "pubspec.lock")}: ${message}")
				Ok(pins) => Build.all(pins.map(download)).map(|built| { run: |command| run_with(spec, toolchain, pins, built, command) })
			}
			_ => Build.fail("the Dart project is incomplete")
		},
	).with_origins([pub_dev])

	run : Workspace, Command -> Build(Build.Built)
	run = |self, command| (self.run)(command)
}

pub_dev = "https://pub.dev"

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else "${root}/${path}"

## A package of pub.dev, with the SHA-256 of its archive.
Pin : { id : Str, sha256 : Str }

## Reads the lockfile that `dart pub` writes. Packages from `path:` come from
## the plan's sources.
read_lock : Str -> Try(List(Pin), Str)
read_lock = |text| entries(text).map_try(
	|{ key, lines }| {
		field = |name| lines.find_first(|line| line.starts_with("${name}: ")).map_ok(|line| unquote(line.drop_prefix("${name}: "))) ?? ""
		match field("source") {
			"path" => Ok([])
			"hosted" if field("url") != pub_dev => Err("${key} comes from ${field("url")}, and Six only downloads from ${pub_dev}")
			"hosted" if field("sha256") == "" => Err("${key} has no sha256; run `dart pub get` with Dart 2.19 or later")
			"hosted" => Ok([{ id: "${field("name")}-${field("version")}", sha256: field("sha256") }])
			"sdk" => Err("${key} is part of Flutter, which Six does not supply")
			source => Err("${key} has the source ${source}, which Six cannot download")
		}
	},
).map_ok(|pins| pins.join())

## The entries of `packages`, each with the lines beneath it.
entries : Str -> List({ key : Str, lines : List(Str) })
entries = |text| text.replace_each("\r\n", "\n").split_on("\n").fold(
	{ inside: Bool.False, found: [] },
	|{ inside, found }, line| if line == "" {
		{ inside, found }
	} else if !line.starts_with(" ") {
		{ inside: line == "packages:", found }
	} else if !inside {
		{ inside, found }
	} else if !line.starts_with("   ") {
		{ inside, found: found.append({ key: line.trim().drop_suffix(":"), lines: [] }) }
	} else {
		match found.last() {
			Ok(entry) => { inside, found: found.drop_last(1).append({ ..entry, lines: entry.lines.append(line.trim()) }) }
			Err(_) => { inside, found }
		}
	},
).found

unquote : Str -> Str
unquote = |text| text.drop_prefix("\"").drop_suffix("\"")

download : Pin -> Build(Build.Built)
download = |{ id, sha256 }| Build.fetch({
	name: "//pub:${id}",
	group: "pub",
	url: "${pub_dev}/api/archives/${id.replace_each("+", "%2B")}.tar.gz",
	digest: Sha256(sha256),
	unpack: TarGz({ strip: 0 }),
})

run_with : Pub.Spec, Str, List(Pin), List(Build.Built), Pub.Command -> Build(Build.Built)
run_with = |spec, toolchain, pins, built, command| {
	# A checkout may hold what `dart` and this command made there.
	made = command.outputs.map(|path| under(command.directory, path))
	source = |path| Build.source_without(path, path, [".dart_tool"].concat(made.keep_if(|other| other.starts_with("${path}/")).map(|other| other.drop_prefix("${path}/"))))
	own = ["pubspec.yaml", "pubspec.lock"].map(|file| under(spec.root, file))
	stated = spec.sources.concat(command.sources).fold(own, |kept, path| if (kept.contains(path)) kept else kept.append(path))
	outermost = stated.drop_if(|path| stated.any(|other| path.starts_with("${other}/")))
	Build.task(
		command.name,
		command.group,
		RunIn({
			directory: if (command.directory == ".") "" else command.directory,
			stdout: "log",
			toolchain,
			argv: [
				"/bin/sh",
				"-c",
				Build.keeping([
					"(cd ${Build.quoted(Build.input_path(spec.root))} && dart pub get --offline --enforce-lockfile) >&2",
					Str.join_with(command.argv.map(Build.quoted), " "),
				]),
				"six",
			].concat(command.outputs),
			env: [
				{ name: "HOME", value: "/tmp" },
				{ name: "PATH", value: "/usr/lib/dart/bin:/usr/bin:/bin" },
				{ name: "PUB_CACHE", value: Build.input_path(".six/pub") },
			],
			inputs: outermost.map(source).concat(command.inputs).concat(
				pins.map_with_index(
					|{ id, sha256 }, i| match built.get(i) {
						# Pub compares this text with the lockfile. Six has checked that
						# the archive has that hash.
						Ok(archive) => [Build.artifact(archive, "source", ".six/pub/hosted/pub.dev/${id}"), Build.text(sha256, ".six/pub/hosted-hashes/pub.dev/${id}.sha256")]
						Err(_) => []
					},
				).join(),
			),
			outputs: [Build.output("files", "files")],
		}),
	)
}
