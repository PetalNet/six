import Build
import Node
import Oils

## Runs a Dart or Flutter project's tools as cached actions, with the packages
## that its pubspec.lock pins. Six downloads and verifies them, and the real
## `dart pub get --offline` resolves them in the sandbox.
Pub := [].{
	Spec : {
		## Prefixes the names of the tasks.
		name : Str,

		## The directory of pubspec.lock, or empty for the plan's own.
		root : Str,

		## The toolchain, such as `Pub.dart` or `Pub.flutter` returns.
		sdk : Build(Str),

		## Files and directories that every command reads: the pubspec.yaml of
		## each workspace member, and the packages that `path:` names. All
		## paths are relative to the plan.
		sources : List(Str),

		## Packages of pub.dev that the analyzer plugins in
		## analysis_options.yaml need and pubspec.lock does not pin. The
		## analyzer resolves its plugins apart from the project, among these
		## and the locked packages.
		plugins : List({ name : Str, version : Str, sha256 : Str }),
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

	## A Flutter SDK for x86-64 Linux, which has its own Dart. Its SHA-256 is in
	## https://storage.googleapis.com/flutter_infra_release/releases/releases_linux.json.
	flutter : { version : Str, sha256 : Str } -> Build(Str)
	flutter = |{ version, sha256 }| Node.glibc({
		x64: "${sha256} https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${version}-stable.tar.xz\n",
		arm64: "",
	})

	## The hosted packages that pubspec.lock pins, ready for commands to use.
	workspace : Spec -> Build(Workspace)
	workspace = |spec| Build.all([spec.sdk, Build.read_source(under(spec.root, "pubspec.lock"), |text| Ok(text))]).and_then(
		|texts| match texts {
			[toolchain, lock] => {
				with_flutter = toolchain.contains("/flutter_linux_")
				match read_lock(lock, with_flutter) {
					Err(message) => Build.fail("${under(spec.root, "pubspec.lock")}: ${message}")
					Ok(pins) => Build.all([if (with_flutter) flutter_tool(spec.name, toolchain) else Build.ready([]), supply(with_plugins(pins, spec.plugins))]).map(
						|inputs| { run: |command| run_with(spec, toolchain, with_flutter, inputs.join(), command) },
					)
				}
			}
			_ => Build.fail("the Dart project is incomplete")
		},
	).with_origins([pub_dev, Oils.origin])

	run : Workspace, Command -> Build(Build.Built)
	run = |self, command| (self.run)(command)
}

pub_dev = "https://pub.dev"

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else "${root}/${path}"

## A package of pub.dev, with the SHA-256 of its archive.
Pin : { id : Str, sha256 : Str }

with_plugins : List(Pin), List({ name : Str, version : Str, sha256 : Str }) -> List(Pin)
with_plugins = |locked, plugins| locked.concat(
	plugins.map(|{ name, version, sha256 }| { id: "${name}-${version}", sha256 }).drop_if(|pin| locked.any(|other| other.id == pin.id)),
)

## Reads the lockfile that `dart pub` writes. Packages from `path:` come from
## the plan's sources.
read_lock : Str, Bool -> Try(List(Pin), Str)
read_lock = |text, with_flutter| entries(text).map_try(
	|{ key, lines }| {
		field = |name| lines.find_first(|line| line.starts_with("${name}: ")).map_ok(|line| unquote(line.drop_prefix("${name}: "))) ?? ""
		match field("source") {
			"path" => Ok([])
			"hosted" if field("url") != pub_dev => Err("${key} comes from ${field("url")}, and Six only downloads from ${pub_dev}")
			"hosted" if field("sha256") == "" => Err("${key} has no sha256; run `dart pub get` with Dart 2.19 or later")
			"hosted" => Ok([{ id: "${field("name")}-${field("version")}", sha256: field("sha256") }])
			"sdk" if with_flutter => Ok([])
			"sdk" => Err("${key} is part of Flutter; set `sdk` to `Pub.flutter`")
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

cache_path = ".six/pub"

## Pub's cache with these packages.
supply : List(Pin) -> Build(List(Build.Input))
supply = |pins| Build.all(pins.map(download)).map(
	|built| built.map_with_index(
		|archive, i| match pins.get(i) {
			# Pub compares this text with the lockfile. Six has checked that the
			# archive has that hash.
			Ok({ id, sha256 }) => [Build.artifact(archive, "source", "${cache_path}/hosted/pub.dev/${id}"), Build.text(sha256, "${cache_path}/hosted-hashes/pub.dev/${id}.sha256")]
			Err(_) => []
		},
	).join(),
)

## What Flutter's own tool makes on its first run: the packages that it needs,
## from the archives in the SDK, and the list of them.
flutter_tool : Str, Str -> Build(List(Build.Input))
flutter_tool = |name, toolchain| Oils.task(
	"${name}:flutter",
	"pub",
	Run({
		toolchain,
		argv: [Oils.osh, "-c", preload],
		env: env("${tool_path}/cache"),
		inputs: [],
		outputs: [Build.tree("tool", tool_path)],
	}),
).map(|built| [Build.artifact(built, "tool", tool_path)])

# Where the toolchain's Flutter looks for its list.
tool_path = ".six/flutter"

preload : Str
preload = Str.join_with(
	[
		"set -e",
		"mkdir -p ${tool_path}/config",
		"cd /opt/flutter/packages/flutter_tools",
		"tr -d '\"' <pubspec.lock | awk '\$1 == \"name:\" { name = \$2 } \$1 == \"version:\" && name { print \"/opt/flutter/.pub-preload-cache/\" name \"-\" \$2 \".tar.gz\"; name = \"\" }' | xargs dart pub cache preload",
		"dart pub get --offline --enforce-lockfile",
	],
	"\n",
)

# The analyzer passes without the plugins that it cannot load. It makes a
# package for them, whose snapshot exists once they are compiled.
plugins_loaded : Str
plugins_loaded = Str.join_with(
	[
		"for made in /tmp/.dartServer/.plugin_manager/*/pubspec.yaml; do",
		"  if [ -e \"\$made\" ] && [ ! -e \"\${made%/*}/bin/plugin.aot\" ]; then",
		"    (cd \"\${made%/*}\" && dart pub upgrade --offline && dart compile aot-snapshot bin/plugin.dart) >&2 || true",
		"    echo 'six: the analyzer could not load the plugins in analysis_options.yaml. If a package is missing, pin it in `plugins` of `Pub.workspace`.' >&2",
		"    exit 1",
		"  fi",
		"done",
	],
	"\n",
)

env : Str -> List(Build.Env)
env = |cache| [
	{ name: "HOME", value: "/tmp" },
	{ name: "PATH", value: "/usr/lib/dart/bin:/usr/bin:/bin" },
	{ name: "PUB_CACHE", value: Build.input_path(cache) },
]

run_with : Pub.Spec, Str, Bool, List(Build.Input), Pub.Command -> Build(Build.Built)
run_with = |spec, toolchain, with_flutter, supplied, command| {
	# A checkout may hold what `dart` and this command made there.
	made = command.outputs.map(|path| under(command.directory, path))
	source = |path| Build.source_without(path, path, [".dart_tool"].concat(made.keep_if(|other| other.starts_with("${path}/")).map(|other| other.drop_prefix("${path}/"))))
	own = ["pubspec.yaml", "pubspec.lock"].map(|file| under(spec.root, file))
	stated = spec.sources.concat(command.sources).fold(own, |kept, path| if (kept.contains(path)) kept else kept.append(path))
	outermost = stated.drop_if(|path| stated.any(|other| path.starts_with("${other}/")))
	Oils.task(
		command.name,
		command.group,
		RunIn({
			directory: if (command.directory == ".") "" else command.directory,
			stdout: "log",
			toolchain,
			argv: [
				Oils.osh,
				"-c",
				Build.keeping([
					"(cd ${Build.quoted(Build.input_path(spec.root))} && ${if (with_flutter) "flutter" else "dart"} pub get --offline --enforce-lockfile) >&2",
					Str.join_with(command.argv.map(Build.quoted), " "),
					plugins_loaded,
				]),
				"six",
			].concat(command.outputs),
			env: env(cache_path).concat(
				if (with_flutter) [
					{ name: "FLUTTER_ROOT", value: "/opt/flutter" },
					{ name: "FLUTTER_ALREADY_LOCKED", value: "true" },
					{ name: "FLUTTER_SUPPRESS_ANALYTICS", value: "true" },
				] else [],
			),
			inputs: outermost.map(source).concat(command.inputs).concat(supplied),
			outputs: [Build.output("files", "files")],
		}),
	)
}
