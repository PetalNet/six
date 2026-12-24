import Build
import PubGrub
import Zig

## One release of a package: any build, with a name and a version. A repository
## lists those that others can use in its plan's `exports`:
##
## ```roc
## exports : Package.Target -> List(Package)
## exports = |_| [
## 	Package.new({ name: "app", version: "1.2.0", outputs: ["app"], build: |_| Cargo.build(app) }),
## ]
## ```
##
## Four things stay apart. A `Requirement` says which versions would do. A
## package URL, such as `pkg:six/acme/parser@1.2.3`, says which release was
## chosen. A `Source` says where its files are, which a hash pins. And the key
## of each action, which Six computes from what the action reads, says whether
## its result can be reused.
Package := {
	name : Str,

	## Three numbers, such as `1.2.3`.
	version : Str,

	## What the build's result supplies.
	outputs : List(Str) ?? ["result"],

	## The packages that both functions below can use, with versions such as
	## `1.2.3` or `^1.2.3`.
	needs : List({ name : Str, version : Str }) ?? [],

	## Finds more `needs`, perhaps in what the ones above build.
	discover : [Nothing, With((Package.Needed -> Build(List({ name : Str, version : Str }))))] ?? Nothing,
	build : (Package.Needed -> Build(Build.Built)),
}.{

	## What a build is for: `X64Linux`, `Arm64Linux`, `X64Windows` or
	## `Arm64Windows`.
	Target : Zig.Target

	## What a package's needs built, by the names that it has for them.
	Needed : List({ name : Str, built : Build.Built })

	## One of them, as in
	## `Build.artifact(Package.at(needed, "parser"), "result", "deps/parser")`.
	at : Needed, Str -> Build.Built
	at = |needed, name| needed.find_first(|one| one.name == name).map_ok(|{ built, .. }| built) ?? { producer: "${name}, which is not among the package's needs" }

	## A package and the versions of it that would do: `1.2.3` for only that one,
	## or `^1.2.3` for compatible later ones too. `name` is `parser` for a
	## package of this repository, or `acme/parser` for one in a namespace.
	Requirement : { name : Str, version : Str }

	## Each offers packages. The plan puts those from elsewhere in a namespace,
	## where they find each other by their plain names, so none can take the place
	## of another's.
	Source : [
		## This repository's own, such as its plan's `exports`.
		Here((Package.Target -> List(Package))),

		## The `exports` of the `plan.roc` in `directory` of a `.tar.gz` with one
		## directory at its top, such as
		## `https://codeload.github.com/acme/parser/tar.gz/COMMIT`. The plan runs
		## in the sandbox, and its builds see only the files beside it.
		Project({ namespace : Str, url : Str, directory : Str }),
	]

	## A package of another repository.
	Use := {
		## The repository and a commit, as in `GitHub("acme/tools", "COMMIT")`, or
		## a name for it and a URL, as for `Project` below.
		from : [GitHub(Str, Str), Archive(Str, Str)],
		name : Str,

		## The versions that would do, if the repository has several.
		version : Str ?? "*",

		## Where the repository's `plan.roc` is.
		directory : Str ?? "",
		target : Target ?? X64Linux,

		## Servers besides the repository's own that its builds download from.
		origins : List(Str) ?? [],
	}

	## Builds a package of another repository, with all the outputs that it has.
	## `six build NAME` builds it too. `six pin` records the hash of the
	## repository's archive in `six.pins` the first time.
	##
	## ```roc
	## lua = Package.use({ from: GitHub("acme/packages", "COMMIT"), name: "lua" })
	## ```
	use : Use -> Build(Build.Built)
	use = |{ from, name, version, directory, target, origins: others }| {
		(namespace, url) = match from {
			GitHub(repository, commit) => (repository, "https://codeload.github.com/${repository}/tar.gz/${commit}")
			Archive(repository, address) => (repository, address)
		}
		wanted = "${namespace}/${name}"
		resolved = Package.resolve({ sources: [Project({ namespace, url, directory })], needs: [Package.require(wanted, version)], target })
		Build.target({ name: "//${wanted}", group: name, outputs: ["*"] }, resolved.with_origins(others).and_then(|all| Package.build(all, wanted)))
	}

	Spec := {
		## Prefixes the names of the tasks.
		name : Str ?? "//packages",

		## If two offer the same release, the first one supplies it.
		sources : List(Source),
		needs : List(Requirement),

		## The file that pins the archives in `sources`, which
		## `six pin FILE` writes.
		pins : Str ?? "six.pins",

		## What packages build for.
		target : Target ?? X64Linux,
	}

	Resolved : {
		## The package URL of each release that `needs` leads to.
		releases : List(Str),
		build : (Str -> Build(Build.Built)),
	}

	## Fills in what a package leaves out, so that a list can hold different ones.
	new : Package -> Package
	new = |one| one

	require : Str, Str -> Requirement
	require = |name, version| { name, version }

	## Chooses one release of each package, the newest that fit together. A
	## package whose `discover` command finds more requirements can change the
	## choice, so Six repeats it until nothing is left to discover. Only what
	## `discover` commands need is built before that.
	##
	## Packages can download from the servers of `sources`, and from the registries
	## of Cargo, npm and Pub. Others need `with_origins`, such as
	## `.with_origins(["https://www.lua.org"])`.
	resolve : Spec -> Build(Resolved)
	resolve = |spec| (if (spec.sources.map(origins).join().is_empty()) Build.ready("") else Build.read_source(spec.pins, |text| Ok(text))).and_then(
		|text| Build.all(spec.sources.map_with_index(|source, i| load(spec, i, source, { file: spec.pins, text }))),
	).and_then(
		|offered| match catalog(offered, spec.needs) {
			Ok(known) => settle(spec, known, [])
			Err(message) => Build.fail(message)
		},
	).with_origins(registries.concat(spec.sources.map(origins).join()))

	## Builds a chosen package. Its output `result` is what its command makes, a
	## file or a directory.
	build : Resolved, Str -> Build(Build.Built)
	build = |self, name| (self.build)(name)

	# The rest is for the platform. Another project's plan asks this one's for
	# `//export/TARGET`, which lists its packages. `//export/TARGET/NAME@VERSION`
	# is a package's build, and `:discover` after that what it discovers. The
	# names of what it needs follow, after spaces.
	entry_prefix : Str
	entry_prefix = "//export/"

	entries : (Package.Target -> List(Package)), Str -> List(Build(Build.Built))
	entries = |exports, entry| {
		words = entry.drop_prefix(entry_prefix).split_on(" ")
		(triple, id) = match (words.first() ?? "").split_first("/") {
			Ok({ before, after }) => (before, after)
			Err(_) => (words.first() ?? "", "")
		}
		needed = words.drop_first(1).map(|name| { name, built: { producer: need_name(name) } })
		offered = match Zig.from_triple(triple) {
			Ok(target) => exports(target)
			Err(_) => return [Build.fail("this version of Six does not know the target ${triple}")]
		}
		if id == "" {
			return [Build.target({ name: entry, group: "package", outputs: [listing] }, Build.later(file(listing, Json.to_str(offered.map(listed)))))]
		}
		match offered.find_first(|one| id == own_id(one) or id == "${own_id(one)}${discovering}") {
			Err(_) => [Build.fail("the plan exports no package ${id}")]
			Ok(one) if id == own_id(one) => [Build.target({ name: entry, group: "package", outputs: one.outputs }, Build.later((one.build)(needed)))]
			Ok(one) => [Build.target({ name: entry, group: "package", outputs: [found_needs] }, Build.later(found_by(one, needed)))]
		}
	}
}

## Servers of public packages, which the libraries for those use.
registries = ["https://static.crates.io", "https://static.rust-lang.org", "https://dl.google.com", "https://registry.npmjs.org", "https://pub.dev"]

own_id : Package -> Str
own_id = |{ name, version, .. }| "${name}@${version}"

discovering = ":discover"

listing = "packages.json"

found_needs = "needs.json"

need_name : Str -> Str
need_name = |name| "//needs/${name}"

file : Str, Str -> Build(Build.Built)
file = |name, text| Build.task(
	"//package:${name}",
	"package",
	Run({
		toolchain: "bootstrap.lock",
		argv: [Build.input_path("six-configure"), "--copy", name, Build.output_path(name)],
		env: [],
		inputs: [Build.source(".out/six-configure", "six-configure"), Build.text(text, name)],
		outputs: [Build.output(name, name)],
	}),
)

## The requirements that a package's `discover` leads to, as a file.
found_by : Package, Package.Needed -> Build(Build.Built)
found_by = |one, needed| match one.discover {
	Nothing => Build.fail("${own_id(one)} discovers nothing")
	With(discover) => discover(needed).and_then(|needs| file(found_needs, Json.to_str(needs)))
}

## `needs` has whole names. A package finds each of them by the name that it
## uses, `plain`.
Need : { plain : Str, name : Str, range : PubGrub.Versions }

## What a release is made from: a package of this plan, or one that another
## project's plan calls `entry`.
Work : [Own(Package), Other({ project : Project, entry : Str })]

## Another project: its archive, and its compiled plan.
Project : { files : Str, directory : Str, plan : Str }

Release : { name : Str, namespace : Str, version : PubGrub.Version, id : Str, outputs : List(Str), discovers : Bool, work : Work, needs : List(Need) }

Catalog : { releases : List(Release), wanted : List(Need) }

## What a package discovered when it saw the releases in `seen`.
Found : { id : Str, seen : Set(Str), needs : List(Need) }

## A chosen release with everything beneath it: those it uses itself, by plain
## name, and all that it reaches.
Node : { release : Release, uses : List({ plain : Str, id : Str }), reaches : Set(Str) }

under : Str, Str -> Str
under = |root, path| if (root == "" or root == ".") path else if (path == "" or path == ".") root else "${root}/${path}"

origins : Package.Source -> List(Str)
origins = |source| match source {
	Here(_) => []
	Project({ url, .. }) => [origin(url)]
}

origin : Str -> Str
origin = |url| Str.join_with(url.split_on("/").take_first(3), "/")

Listed : { name : Str, version : Str, outputs : List(Str), needs : List(Package.Requirement), discovers : Bool }

listed : Package -> Listed
listed = |{ name, version, outputs, needs, discover, .. }| {
	discovers = match discover {
		With(_) => Bool.True
		Nothing => Bool.False
	}
	{ name, version, outputs, needs, discovers }
}

read_listing : Str, Str -> Try(List(Listed), Str)
read_listing = |path, text| {
	parsed : Try(List(Listed), _)
	parsed = Json.parse(text)
	parsed.map_err(|InvalidJson(reason)| "${path}: ${reason}")
}

read_needs : Str, Str -> Try(List(Package.Requirement), Str)
read_needs = |path, text| {
	parsed : Try(List(Package.Requirement), _)
	parsed = Json.parse(text)
	parsed.map_err(|InvalidJson(reason)| "${path}: ${reason}")
}

## The releases that a source offers.
load : Package.Spec, U64, Package.Source, { file : Str, text : Str } -> Build(List(Release))
load = |spec, i, source, pins| match source {
	Here(exports) => from_try(exports(spec.target).map_try(|one| release("", listed(one), Own(one))))
	Project({ namespace, url, directory }) => Build.fetch({ name: "${spec.name}:source-${i.to_str()}", group: "package", url, digest: Build.pinned(pins, url), unpack: TarGz({ strip: 1 }) }).and_then(
		|archive| compile("${spec.name}:plan-${i.to_str()}", Build.artifact(archive, under("source", directory), "project")).and_then(
			|compiled| {
				project = { files: archive.producer, directory, plan: compiled.producer }
				all = "${Package.entry_prefix}${Zig.triple(spec.target)}"
				enter(project, { name: "${spec.name}:exports-${i.to_str()}", outputs: [listing], entry: all, uses: [] }).and_then(|built| Build.read(built, listing, |text| read_listing("the packages of ${url}", text))).and_then(
					|offered| from_try(offered.map_try(|one| release(namespace, one, Other({ project, entry: "${all}/${one.name}@${one.version}" })))),
				)
			},
		),
	)
}

## Compiles another project's plan. Roc can import any file it can see as text,
## so a stranger's never compiles with the user's plan, but in the sandbox.
compile : Str, Build.Input -> Build(Build.Built)
compile = |name, project| Build.task(
	name,
	"package",
	Run({
		toolchain: "bootstrap.lock",
		argv: ["/roc", "build", "project/plan.roc", "--opt=dev", "--output=${Build.output_path("six-configure")}"],
		env: [{ name: "HOME", value: "/tmp" }],
		inputs: [project, Build.source(".out/platform", "project/.out/platform")],
		outputs: [Build.output("six-configure", "six-configure")],
	}),
)

enter : Project, { name : Str, outputs : List(Str), entry : Str, uses : List({ name : Str, task : Str }) } -> Build(Build.Built)
enter = |{ files, directory, plan }, { name, outputs, entry, uses }| Build.enter({ name, group: "package", outputs, entry, workspace: { files, directory, plan, uses } })

from_try : Try(a, Str) -> Build(a)
from_try = |result| match result {
	Ok(value) => Build.ready(value)
	Err(message) => Build.fail(message)
}

release : Str, Listed, Work -> Try(Release, Str)
release = |namespace, offered, work| {
	name = whole(namespace, offered.name)
	if offered.name.contains("/") or !is_name(name) {
		return Err("${name} is not a package name")
	}
	version = PubGrub.version(offered.version).map_err(|message| "${name}: ${message}")?
	id = "${name}@${offered.version}"
	needs = needed_by(namespace, id, offered.needs)?
	Ok({ name, namespace, version, id, outputs: offered.outputs, discovers: offered.discovers, work, needs })
}

## A package's name with its namespace. One with a namespace has it already.
whole : Str, Str -> Str
whole = |namespace, name| {
	short = name.drop_prefix(url_prefix)
	if (namespace == "" or short.contains("/")) short else "${namespace}/${short}"
}

url_prefix = "pkg:six/"

## Whether every part of a name is safe in a path and in a package URL.
is_name : Str -> Bool
is_name = |name| name.split_on("/").all(
	|part| part != "" and !part.starts_with(".") and part.to_utf8().all(|c| (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.'),
)

needed_by : Str, Str, List(Package.Requirement) -> Try(List(Need), Str)
needed_by = |namespace, user, requirements| requirements.map_try(
	|{ name: written, version }| {
		plain = written.drop_prefix(url_prefix)
		name = whole(namespace, written)
		if (is_name(name)) PubGrub.range(version).map_ok(|range| { plain, name, range }).map_err(|message| "${user} needs ${name}: ${message}") else Err("${user} needs ${written}, which is not a package name")
	},
)

catalog : List(List(Release)), List(Package.Requirement) -> Try(Catalog, Str)
catalog = |offered, requirements| {
	wanted = needed_by("", "the plan", requirements)?
	releases = offered.fold_try(
		[],
		|known, theirs| match theirs.find_first(|one| theirs.count_if(|other| other.id == one.id) > 1) {
			Ok({ id, .. }) => Err("one source has two packages ${id}")
			Err(_) => Ok(known.concat(theirs.drop_if(|one| known.any(|other| other.id == one.id))))
		},
	)?
	Ok({ releases, wanted })
}

## Chooses releases, then lets the packages that can `discover` more, until none
## is left. `found` is what they have found so far, and only grows.
settle : Package.Spec, Catalog, List(Found) -> Build(Package.Resolved)
settle = |spec, known, found| {
	# What a package found beside other releases still holds back the choice, or
	# the two could go back and forth.
	stated = |{ id, needs, .. }| needs.concat(found.keep_if(|one| one.id == id).map(|one| one.needs).join()).map(|{ name, range, .. }| { name, range })
	releases = known.releases.fold(Dict.empty(), |all, one| all.insert(one.name, (all.get(one.name) ?? []).append({ version: one.version, needs: stated(one) })))
	match PubGrub.solve(known.wanted.map(|{ name, range, .. }| { name, range }), releases) {
		Err(reasons) => Build.fail("no choice of packages meets every requirement:\n${reasons}")
		Ok(solution) => {
			chosen = solution.map(|{ name, version }| known.releases.keep_if(|one| one.name == name and one.version == version)).join()
			match arrange(known.wanted, chosen, found) {
				Cycle(names) => Build.fail("packages need each other: ${Str.join_with(names, " -> ")}")
				Undiscovered({ nodes, pending }) => Build.all(pending.map(|node| discover(spec, nodes, node))).and_then(|more| settle(spec, known, found.concat(more)))
				Arranged(nodes) => Build.ready({
					releases: nodes.map(|{ release: one, .. }| "${url_prefix}${one.id}"),
					build: |wanted| match nodes.find_first(|node| node.release.name == whole("", wanted)) {
						Ok(node) => with_reached(spec, nodes, node).and_then(|_| build_one(spec, node))
						Err(_) => Build.fail("the plan's packages do not include ${wanted}")
					},
				})
			}
		}
	}
}

## How far each chosen release has come. `nodes` holds those with nothing left to
## discover, each after those it uses, and `pending` those that can
## `discover` more next. Releases on `path` are the ones being looked at.
Progress : { nodes : List(Node), done : Dict(Str, Node), pending : List(Node), stuck : Set(Str), path : List(Str), cycles : List(List(Str)) }

arrange : List(Need), List(Release), List(Found) -> [Arranged(List(Node)), Undiscovered({ nodes : List(Node), pending : List(Node) }), Cycle(List(Str))]
arrange = |wanted, chosen, found| {
	releases = Dict.from_list(chosen.map(|one| (one.name, one)))
	start = { nodes: [], done: Dict.empty(), pending: [], stuck: Set.empty(), path: [], cycles: [] }
	{ nodes, pending, cycles, .. } = visit(releases, found, start, wanted)
	match cycles.first() {
		_ if !pending.is_empty() => Undiscovered({ nodes, pending })
		Ok(names) => Cycle(names)
		Err(_) => Arranged(nodes)
	}
}

visit : Dict(Str, Release), List(Found), Progress, List(Need) -> Progress
visit = |releases, found, start, needs| needs.fold(
	start,
	|progress, { name, .. }| match releases.get(name) {
		Ok(one) if !progress.done.contains(name) and !progress.stuck.contains(name) => match progress.path.find_first_index(|other| other == name) {
			Ok(from) => { ..progress, cycles: progress.cycles.append(progress.path.drop_first(from).append(name)) }
			Err(_) => {
				before = visit(releases, found, { ..progress, path: progress.path.append(name) }, one.needs)
				(after, state) = match (node_with(before, one, one.needs), one.discovers) {
					(Ok(node), True) => match found.find_first(|fact| fact.id == one.id and fact.seen == node.reaches) {
						Err(_) => (before, Pending(node))
						Ok(fact) => {
							all = one.needs.concat(fact.needs)
							more = visit(releases, found, before, fact.needs)
							(more, node_with(more, one, all).map_ok(|whole_node| Done(whole_node)) ?? Stuck)
						}
					}
					(Ok(node), False) => (before, Done(node))
					(Err(_), _) => (before, Stuck)
				}
				next = { ..after, path: progress.path }
				match state {
					Done(node) => { ..next, nodes: next.nodes.append(node), done: next.done.insert(name, node) }
					Pending(node) => { ..next, pending: next.pending.append(node), stuck: next.stuck.insert(name) }
					Stuck => { ..next, stuck: next.stuck.insert(name) }
				}
			}
		}
		_ => progress
	},
)

## A release with what it uses, if all of that is done.
node_with : Progress, Release, List(Need) -> Try(Node, [KeyNotFound])
node_with = |{ done, .. }, one, needs| {
	used = needs.map_try(|{ plain, name, .. }| done.get(name).map_ok(|node| { plain, node }))?
	Ok({
		release: one,
		uses: used.fold(
			[],
			|kept, { plain, node }| {
				use = { plain, id: node.release.id }
				if (kept.contains(use)) kept else kept.append(use)
			},
		),
		reaches: used.fold(Set.empty(), |all, { node, .. }| node.reaches.to_list().fold(all.insert(node.release.id), |kept, id| kept.insert(id))),
	})
}

## Everything that a package reaches, as one build. Later tasks name what they
## need of it.
with_reached : Package.Spec, List(Node), Node -> Build(List(Build.Built))
with_reached = |spec, nodes, { reaches, .. }| Build.all(nodes.keep_if(|node| reaches.contains(node.release.id)).map(|node| build_one(spec, node)))

task_name : Package.Spec, Str -> Str
task_name = |spec, id| "${spec.name}:${id}"

build_one : Package.Spec, Node -> Build(Build.Built)
build_one = |spec, { release: { id, outputs, work, .. }, uses, .. }| {
	name = task_name(spec, id)
	match work {
		Own(one) => Build.target({ name, group: "package", outputs }, (one.build)(needed(spec, uses)))
		Other({ project, entry }) => enter(project, { name, outputs, entry: entry_with(entry, uses), uses: used(spec, uses) })
	}
}

discover : Package.Spec, List(Node), Node -> Build(Found)
discover = |spec, nodes, node| {
	{ id, namespace, work, .. } = node.release
	name = "${task_name(spec, id)}${discovering}"
	with_reached(spec, nodes, node).and_then(
		|_| match work {
			Own(one) => Build.target({ name, group: "package", outputs: [found_needs] }, found_by(one, needed(spec, node.uses)))
			Other({ project, entry }) => enter(project, { name, outputs: [found_needs], entry: entry_with("${entry}${discovering}", node.uses), uses: used(spec, node.uses) })
		},
	).and_then(
		|built| Build.read(
			built,
			found_needs,
			|text| {
				requirements = read_needs("what ${id} discovered", text)?
				needs = needed_by(namespace, id, requirements)?
				Ok({ id, seen: node.reaches, needs })
			},
		),
	)
}

entry_with : Str, List({ plain : Str, id : Str }) -> Str
entry_with = |entry, uses| Str.join_with([entry].concat(uses.map(|{ plain, .. }| plain)), " ")

needed : Package.Spec, List({ plain : Str, id : Str }) -> Package.Needed
needed = |spec, uses| uses.map(|{ plain, id }| { name: plain, built: { producer: task_name(spec, id) } })

used : Package.Spec, List({ plain : Str, id : Str }) -> List({ name : Str, task : Str })
used = |spec, uses| uses.map(|{ plain, id }| { name: need_name(plain), task: task_name(spec, id) })
