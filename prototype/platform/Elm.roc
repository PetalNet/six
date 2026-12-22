import Build

## Elm packages for the `elm` and `lamdera` of any task, such as a pnpm script.
Elm := [].{
	Spec : {
		name : Str,
		group : Str,

		## The elm.json files whose packages to supply.
		projects : List(Str),

		## Others that a tool asks for, such as `elm/json@1.1.3`.
		extra : List(Str),

		## The file that pins every download. `six pin FILE` writes it.
		pins : Str,

		## A toolchain with Node and busybox, such as `Node.release` returns.
		node : Build(Str),
	}

	## Elm's package cache for version 0.19.1, as the output `home`. Tasks take
	## it as an input and name that directory in `ELM_HOME`. Nothing else is
	## there, so Elm cannot use a package that no elm.json or plan names.
	home : Spec -> Build(Build.Built)
	home = |spec| Build.all([Build.read_source(spec.pins, |text| Ok(text))].concat(spec.projects.map(|path| Build.read_source(path, |text| Ok(text))))).and_then(
		|texts| {
			text = texts.first() ?? ""
			wanted = texts.drop_first(1).map(named).join().concat(spec.extra).fold([], |kept, id| if (kept.contains(id)) kept else kept.append(id))
			spec.node.and_then(
				|toolchain| Build.all(wanted.map(|id| download(id, { file: spec.pins, text }))).and_then(
					|archives| Build.task(
						spec.name,
						spec.group,
						Run({
							toolchain,
							argv: ["/usr/local/bin/node", "home.mjs"],
							env: [{ name: "PATH", value: "/usr/bin:/bin" }],
							inputs: archives.map_with_index(|archive, i| Build.artifact(archive, "source", "zips/${(wanted.get(i) ?? "").replace_each("@", "/")}")).append(Build.text(script, "home.mjs")),
							outputs: [Build.output("home", "home")],
						}),
					),
				),
			)
		},
	).with_origins(["https://codeload.github.com", "https://static.lamdera.com"])
}

## The packages in an elm.json, which gives each as `"author/name": "1.0.0"`.
named : Str -> List(Str)
named = |text| text.split_on("\"").fold(
	{ name: "", found: [] },
	|{ name, found }, part| if part.contains("/") {
		{ name: part, found }
	} else if part.trim() == ":" {
		{ name, found }
	} else {
		{ name: "", found: if (name == "" or part.split_on(".").len() != 3) found else found.append("${name}@${part}") }
	},
).found

## Where Elm's own registry sends it for a package. Lamdera serves its own.
download : Str, { file : Str, text : Str } -> Build(Build.Built)
download = |id, pins| match id.split_first("@") {
	Err(_) => Build.fail("${id} is not an Elm package such as elm/json@1.1.4")
	Ok({ before, after }) => {
		url = if (before.starts_with("lamdera/")) "https://static.lamdera.com/r/${before}/pack-${after}.zip" else "https://codeload.github.com/${before}/legacy.zip/refs/tags/${after}"
		Build.fetch({ name: "//elm:${id}", group: "elm", url, digest: Build.pinned(pins, url), unpack: File })
	}
}

## Lays the packages out as `elm` does, with the list that it keeps of them:
## how many there are, then each name with its newest and other versions.
script : Str
script = Str.join_with(
	[
		"import { spawnSync } from \"node:child_process\";",
		"import { cpSync, existsSync, mkdirSync, readdirSync, writeFileSync } from \"node:fs\";",
		"const packages = \"/tmp/out/home/0.19.1/packages\";",
		"const long = (n) => { const bytes = Buffer.alloc(8); bytes.writeUInt32BE(n, 4); return bytes; };",
		"const listed = [];",
		"let count = 0, names = 0;",
		"for (const author of readdirSync(\"zips\").sort()) for (const name of readdirSync(\"zips/\" + author).sort()) {",
		"  const versions = readdirSync(\"zips/\" + author + \"/\" + name).map((version) => version.split(\".\").map(Number));",
		"  for (const version of versions.map((numbers) => numbers.join(\".\"))) {",
		"    const id = [author, name, version].join(\"/\");",
		"    mkdirSync(\"/tmp/unzipped/\" + id, { recursive: true });",
		"    const unzip = spawnSync(\"/bin/busybox\", [\"unzip\", \"-q\", \"zips/\" + id, \"-d\", \"/tmp/unzipped/\" + id], { stdio: \"inherit\" });",
		"    if (unzip.status !== 0) throw new Error(\"cannot unpack \" + id);",
		"    const [root] = readdirSync(\"/tmp/unzipped/\" + id);",
		"    mkdirSync(packages + \"/\" + id, { recursive: true });",
		"    for (const part of [\"elm.json\", \"src\", \"LICENSE\", \"README.md\"]) {",
		"      const from = [\"/tmp/unzipped\", id, root, part].join(\"/\");",
		"      if (existsSync(from)) cpSync(from, packages + \"/\" + id + \"/\" + part, { recursive: true });",
		"    }",
		"  }",
		"  const [newest, ...others] = versions.sort((a, b) => b[0] - a[0] || b[1] - a[1] || b[2] - a[2]);",
		"  count += versions.length, names += 1;",
		"  for (const text of [author, name]) listed.push(Buffer.from([text.length]), Buffer.from(text));",
		"  listed.push(Buffer.from(newest), long(others.length), ...others.map((version) => Buffer.from(version)));",
		"}",
		"writeFileSync(packages + \"/registry.dat\", Buffer.concat([long(count), long(names), ...listed]));",
		"",
	],
	"\n",
)
