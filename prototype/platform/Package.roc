import Build
import PubGrub
import Recipe
import "Recipe.roc" as recipe_module : Str

## Six's own packages: chooses releases that work together, and builds them
## from this repository and other Six projects.
##
## Four things stay apart. A `Requirement` says which versions would do. A
## package URL, such as `pkg:six/acme/parser@1.2.3`, says which release was
## chosen. A `Source` says where its files are, which a hash pins. And the key
## of each action, which Six computes from what the action reads, says whether
## its result can be reused.
Package := [].{

	## A package and the versions of it that would do: `1.2.3` for only that one,
	## or `^1.2.3` for compatible later ones too. `name` is `parser` for a
	## package of this repository, or `acme/parser` for one in a namespace.
	Requirement : { name : Str, version : Str }

	## Each offers the packages that its recipes describe. The plan puts those
	## from elsewhere in a namespace, where they find each other by their plain
	## names, so none can take the place of another's.
	Source : [
		## This repository's own: `Here(Recipes.all)`, given its `Recipes.roc`.
		Here((Str -> List(Recipe))),

		## Those that `Recipes.roc` lists in `directory` of a `.tar.gz` with one
		## directory at its top, such as
		## `https://codeload.github.com/acme/parser/tar.gz/COMMIT`. It runs in the
		## sandbox, and can import the modules beside it.
		Project({ namespace : Str, url : Str, directory : Str }),
	]

	Spec : {
		## Prefixes the names of the tasks.
		name : Str,

		## If two offer the same release, the first one supplies it.
		sources : List(Source),
		needs : List(Requirement),

		## The file that pins the archives in `sources`, which
		## `six pin FILE` writes, or empty if there are none.
		pins : Str,

		## What recipes build for, such as `x86_64-linux-musl`.
		target : Str,
	}

	Resolved : {
		## The package URL of each release that `needs` leads to.
		releases : List(Str),
		build : (Str -> Build(Build.Built)),
	}

	require : Str, Str -> Requirement
	require = |name, version| { name, version }

	## Chooses one release of each package, the newest that fit together. A
	## package whose `discover` command finds more requirements can change the
	## choice, so Six repeats it until nothing is left to discover. Only what
	## `discover` commands need is built before that.
	##
	## `downloads` of a package, except from its project's own server, need
	## `with_origins`, such as `.with_origins(["https://www.lua.org"])`.
	resolve : Spec -> Build(Resolved)
	resolve = |spec| (if (spec.pins == "") Build.ready("") else Build.read_source(spec.pins, |text| Ok(text))).and_then(
		|text| Build.all(spec.sources.map_with_index(|source, i| load(spec, i, source, { file: spec.pins, text }))),
	).and_then(
		|offered| match catalog(offered, spec.needs) {
			Ok(known) => settle(spec, known, [])
			Err(message) => Build.fail(message)
		},
	).with_origins(spec.sources.map(origins).join())

	## Builds a chosen package. Its output `result` is what its command makes, a
	## file or a directory.
	build : Resolved, Str -> Build(Build.Built)
	build = |self, name| (self.build)(name)
}

## Where a package's own files are.
Files : [Checkout(Str), Archive({ built : Build.Built, url : Str, directory : Str })]

## `needs` has whole names. Commands find each of them at `deps/PLAIN`, by the
## name that the recipe uses.
Need : { plain : Str, name : Str, range : PubGrub.Versions }

Release : { name : Str, namespace : Str, version : PubGrub.Version, id : Str, recipe : Recipe, files : Files, needs : List(Need) }

Catalog : { releases : List(Release), wanted : List(Need) }

## What a `discover` command found when it saw the releases in `seen`.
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

read_recipes : Str, Str -> Try(List(Recipe), Str)
read_recipes = |path, text| {
	parsed : Try(List(Recipe), _)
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
	Here(recipes) => from_try(recipes(spec.target).map_try(|recipe| release("", recipe, Checkout(recipe.directory))))
	Project({ namespace, url, directory }) => Build.fetch({ name: "${spec.name}:source-${i.to_str()}", group: "package", url, digest: Build.pinned(pins, url), unpack: TarGz({ strip: 1 }) }).and_then(
		|built| evaluate("${spec.name}:recipes-${i.to_str()}", spec.target, Build.artifact(built, under("source", directory), "project")).and_then(
			|text| from_try(
				match read_recipes("the recipes of ${url}", text) {
					Ok(recipes) => recipes.map_try(|recipe| release(namespace, recipe, Archive({ built, url, directory: under(directory, recipe.directory) })))
					Err(message) => Err(message)
				},
			),
		),
	)
}

## The recipes of another project, as JSON. Roc can import any file it can see
## as text, so a stranger's never runs with the plan, but in the sandbox.
evaluate : Str, Str, Build.Input -> Build(Str)
evaluate = |name, target, project| Build.task(
	name,
	"package",
	Capture({
		toolchain: "bootstrap.lock",
		argv: ["/roc", "project/six-recipes.roc", target],
		env: [{ name: "HOME", value: "/tmp" }],
		inputs: [
			project,
			Build.text(evaluator, "project/six-recipes.roc"),
			Build.text("package [Recipe] {}\n", "six/main.roc"),
			Build.text(recipe_module, "six/Recipe.roc"),
		],
		output: "recipes.json",
	}),
).and_then(|built| Build.read(built, "recipes.json", |text| Ok(text)))

evaluator =
	\\app [main!] { pf: "../six/main.roc" }
	\\
	\\import pf.Recipe
	\\import Recipes
	\\
	\\main! = |args| {
	\\	recipes : List(Recipe)
	\\	recipes = Recipes.all(args.first() ?? "")
	\\	echo!(Json.to_str(recipes))
	\\	Ok({})
	\\}

from_try : Try(a, Str) -> Build(a)
from_try = |result| match result {
	Ok(value) => Build.ready(value)
	Err(message) => Build.fail(message)
}

release : Str, Recipe, Files -> Try(Release, Str)
release = |namespace, recipe, files| {
	name = whole(namespace, recipe.name)
	if recipe.name.contains("/") or !is_name(name) {
		return Err("${name} is not a package name")
	}
	version = PubGrub.version(recipe.version).map_err(|message| "${name}: ${message}")?
	id = "${name}@${recipe.version}"
	needs = needed(namespace, id, recipe.needs)?
	Ok({ name, namespace, version, id, recipe, files, needs })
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

needed : Str, Str, List(Package.Requirement) -> Try(List(Need), Str)
needed = |namespace, user, requirements| requirements.map_try(
	|{ name: written, version }| {
		plain = written.drop_prefix(url_prefix)
		name = whole(namespace, written)
		if (is_name(name)) PubGrub.range(version).map_ok(|range| { plain, name, range }).map_err(|message| "${user} needs ${name}: ${message}") else Err("${user} needs ${written}, which is not a package name")
	},
)

catalog : List(List(Release)), List(Package.Requirement) -> Try(Catalog, Str)
catalog = |offered, requirements| {
	wanted = needed("", "the plan", requirements)?
	releases = offered.fold_try(
		[],
		|known, listed| match listed.find_first(|one| listed.count_if(|other| other.id == one.id) > 1) {
			Ok({ id, .. }) => Err("one source has two packages ${id}")
			Err(_) => Ok(known.concat(listed.drop_if(|one| known.any(|other| other.id == one.id))))
		},
	)?
	Ok({ releases, wanted })
}

## Chooses releases, then runs the `discover` commands that can run, until none
## is left. `found` is what they have found so far, and only grows.
settle : Package.Spec, Catalog, List(Found) -> Build(Package.Resolved)
settle = |spec, known, found| {
	# What a command found beside other releases still holds back the choice, or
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
## discover, each after those it uses, and `pending` those whose `discover`
## command can run next. Releases on `path` are the ones being looked at.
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
				(after, state) = match (node_with(before, one, one.needs), one.recipe.discover) {
					(Ok(node), With(_)) => match found.find_first(|fact| fact.id == one.id and fact.seen == node.reaches) {
						Err(_) => (before, Pending(node))
						Ok(fact) => {
							all = one.needs.concat(fact.needs)
							more = visit(releases, found, before, fact.needs)
							(more, node_with(more, one, all).map_ok(|whole_node| Done(whole_node)) ?? Stuck)
						}
					}
					(Ok(node), Nothing) => (before, Done(node))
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
build_one = |spec, node| run(spec, node, node.release.recipe.build, task_name(spec, node.release.id), "result")

discover : Package.Spec, List(Node), Node -> Build(Found)
discover = |spec, nodes, node| match node.release.recipe.discover {
	Nothing => Build.fail("${node.release.id} discovers nothing")
	With(command) => with_reached(spec, nodes, node).and_then(|_| run(spec, node, command, "${task_name(spec, node.release.id)}:discover", "deps.json")).and_then(
		|built| Build.read(
			built,
			"deps.json",
			|text| {
				requirements = read_needs("deps.json of ${node.release.id}", text)?
				needs = needed(node.release.namespace, node.release.id, requirements)?
				Ok({ id: node.release.id, seen: node.reaches, needs })
			},
		),
	)
}

## Runs a command of a package as an action. The package's own files are at
## their usual paths, and what it uses is at `deps/`.
run : Package.Spec, Node, Recipe.Command, Str, Str -> Build(Build.Built)
run = |spec, { release: { id, recipe: { downloads, ignore, .. }, files, .. }, uses, .. }, { toolchain: lock, argv, env, sources, stdout, output }, name, result| {
	covers = |outer, path| path == outer or path.starts_with("${outer}/")
	inputs = sources.map_try(
		|path| {
			skipped = ignore.keep_if(|other| covers(path, other)).map(|other| other.drop_prefix("${path}/"))
			if path == "deps" or path.starts_with("deps/") {
				Err("${id} has a source at ${path}, where its dependencies go")
			} else if downloads.any(|one| one.path == path) or ignore.any(|other| covers(other, path)) {
				Ok([])
			} else {
				match files {
					Checkout(directory) => Ok([Build.source_without(under(directory, path), path, skipped)])
					Archive({ built, directory, .. }) if skipped.is_empty() => Ok([Build.artifact(built, under("source", under(directory, path)), path)])
					Archive(_) => Err("${id} ignores part of ${path}, which only a package of this repository can")
				}
			}
		},
	).map_ok(|lists| lists.join())
	used = uses.map(|use| Build.artifact({ producer: task_name(spec, use.id) }, "result", "deps/${use.plain}"))
	read = downloads.keep_if(|one| sources.any(|path| covers(path, one.path)))
	match (inputs, toolchain_of(id, files, lock)) {
		(Err(message), _) => Build.fail(message)
		(_, Err(message)) => Build.fail(message)
		(Ok(own), Ok(toolchain)) => Build.all(read.map(|one| fetch("${task_name(spec, id)}/${one.path}", one))).and_then(
			|fetched| {
				all = own.concat(fetched.map_with_index(|built, i| Build.artifact(built, "source", read.get(i).map_ok(|one| one.path) ?? ""))).concat(used)
				made = Build.task(
					name,
					"package",
					if (stdout) Capture({ toolchain, argv, env, inputs: all, output: result }) else Run({ toolchain, argv, env, inputs: all, outputs: [{ name: result, path: result, mount: output, tree: Bool.False }] }),
				)
				# A recipe can build somebody else's archive, whoever wrote it.
				urls = read.map(|one| one.url).fold([], |all_urls, url| if (all_urls.contains(url)) all_urls else all_urls.append(url))
				made.from(
					match files {
						Checkout(_) => Downloads(urls)
						Archive({ built, url, .. }) => Project({ built, url, downloads: urls })
					},
				)
			},
		)
	}
}

fetch : Str, Recipe.Download -> Build(Build.Built)
fetch = |name, { url, digest, unpack, .. }| Build.fetch({
	name,
	group: "package",
	url,
	digest: match digest {
		Sha256(hex) => Sha256(hex)
		Integrity(text) => Integrity(text)
	},
	unpack,
})

## Six installs a toolchain outside the sandbox, so a package from elsewhere can
## only name one that Six carries.
toolchain_of : Str, Files, Str -> Try(Str, Str)
toolchain_of = |id, files, lock| match files {
	Archive(_) if !["bootstrap.lock", "toolchain.lock", "node.lock", "node-glibc.lock"].contains(lock) => Err("${id} comes from elsewhere, so its toolchain must be one that Six carries, not ${lock}")
	_ => Ok(lock)
}
