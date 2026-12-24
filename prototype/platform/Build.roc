## A pure description of work that ends in a value. Nothing runs here: the
## platform owns evaluation and execution.
##
## The value may depend on data that other tasks have yet to build. Every task
## a build mentions runs, whether or not its value is used.
Build(a) := { work : List(Build.Task), state : Build.State(a, Build(a)) }.{
	Env : { name : Str, value : Str }

	## `mount` is empty, or a directory under the inputs where the tool writes
	## this output, so that later actions can mount it at the same path.
	## `tree` keeps a directory as it is, with its relative links. Actions get
	## its entries read-only, in a directory where they can add others.
	Output : { name : Str, path : Str, mount : Str, tree : Bool }
	Input : [
		## `exclude` lists paths inside a directory that the action must not see.
		Source({ source : Str, path : Str, exclude : List(Str) }),

		## `overlay` places each file of an output directory among the files that
		## other inputs put at `path`.
		Artifact({ producer : Str, output : Str, path : Str, overlay : Bool }),
		Text({ text : Str, path : Str }),
	]
	Action : [
		Run({ toolchain : Str, argv : List(Str), env : List(Env), inputs : List(Input), outputs : List(Output) }),

		## Saves the tool's standard output as the only output.
		Capture({ toolchain : Str, argv : List(Str), env : List(Env), inputs : List(Input), output : Str }),

		## Starts the tool in one of its input directories, and saves its
		## standard output as `stdout` beside the other outputs.
		RunIn({ directory : Str, stdout : Str, toolchain : Str, argv : List(Str), env : List(Env), inputs : List(Input), outputs : List(Output) }),
	]
	Unpack : [File, TarGz({ strip : U8 })]

	## The expected digest of a download: hexadecimal, or npm's `sha512-` form.
	## `Unpinned` names a file of the workspace that lacks one. Then the build
	## fails, but `six pin FILE` trusts what the URL serves and adds it there.
	Digest : [Sha256(Str), Sha512(Str), Integrity(Str), Unpinned(Str)]

	## A task whose outputs other tasks can use.
	Built : { producer : Str }

	## A build that needs no built data to know its value.
	ready : a -> Build(a)
	ready = |value| { work: [], state: Ready(value) }

	## Stops the whole build with `message`.
	fail : Str -> Build(a)
	fail = |message| { work: [], state: Failed(message) }

	## Runs a tool in the sandbox.
	task : Str, Str, Action -> Build(Built)
	task = |name, group_name, action| {
		inputs = match action {
			Run(spec) => spec.inputs
			Capture(spec) => spec.inputs
			RunIn(spec) => spec.inputs
		}
		deps = inputs.map(
			|input| match input {
				Artifact(ref) => [ref.producer]
				_ => []
			},
		).join()
		single(name, group_name, deps, Act(action))
	}

	## Downloads `url` once, verifies it, and keeps it as the output `source`,
	## which actions mount read-only. Redirects fail, so the URL's own origin
	## must serve the file.
	fetch : { name : Str, group : Str, url : Str, digest : Digest, unpack : Unpack } -> Build(Built)
	fetch = |{ name, group: group_name, url, digest, unpack }| single(name, group_name, [], Fetch({ url, digest, unpack }))

	## The digest of a URL in the text of `file`, which `six pin` writes.
	pinned : { file : Str, text : Str }, Str -> Digest
	pinned = |{ file, text: pins }, url| match pins.split_on("\n").find_first(|line| line.trim().ends_with(" ${url}")) {
		Ok(line) => Sha256(line.split_on(" ").first() ?? "")
		Err(_) => Unpinned(file)
	}

	## Names several tasks as one.
	group : Str, Str, List(Built) -> Build(Built)
	group = |name, group_name, members| single(name, group_name, members.map(|built| built.producer), Aggregate)

	## The value that `decode` finds in a task's output, or in a file of one that
	## is a directory, such as `files/package.json`. Decoding runs as a cached,
	## sandboxed action, and `Err` stops the build with its message.
	read : Built, Str, (Str -> Try(a, Str)) -> Build(a)
	read = |built, output_name, decode| waiting(Output({ producer: built.producer, output: output_name }), decode)

	## Like `read`, but for a file in the workspace.
	read_source : Str, (Str -> Try(a, Str)) -> Build(a)
	read_source = |path, decode| waiting(Checkout(path), decode)

	## Uses a build's value to decide what to build next.
	and_then : Build(a), (a -> Build(b)) -> Build(b)
	and_then = |build, next| match build.state {
		Ready(value) => {
			chosen = next(value)
			{ work: merge([build.work, chosen.work]), state: chosen.state }
		}
		Failed(message) => fail(message)
		Waiting(wait) => {
			work: build.work,
			state: Waiting({ reads: wait.reads, origins: wait.origins, chooses: Bool.True, parts: wait.parts, next: |texts| (wait.next)(texts).and_then(next) }),
		}
	}

	map : Build(a), (a -> b) -> Build(b)
	map = |build, change| build.and_then(|value| ready(change(value)))

	## Independent builds. Each one goes as far as it can without the others.
	all : List(Build(a)) -> Build(List(a))
	all = |builds| gather(builds, Bool.True)

	## Lets the tasks chosen from data in `build` fetch from `origins`, such as
	## `https://static.crates.io`. What they choose in turn cannot add others.
	with_origins : Build(a), List(Str) -> Build(a)
	with_origins = |build, origins| match build.state {
		Waiting(wait) => {
			work: build.work,
			state: Waiting({ reads: wait.reads, chooses: wait.chooses, parts: wait.parts, origins: wait.origins.concat(origins), next: |texts| (wait.next)(texts).with_origins(origins) }),
		}
		_ => build
	}

	## Names a build, so that a group can select it and tasks can use its
	## `outputs` before the data that decides it exists.
	##
	## The decisions run once however many builds use the target, and names
	## chosen inside it are invisible outside. A name must stand for one build.
	target : { name : Str, group : Str, outputs : List(Str) }, Build(Built) -> Build(Built)
	target = |{ name, group: group_name, outputs }, build| match build.state {
		Failed(message) => fail(message)
		_ => {
			step = erase(build, |built| built.producer)
			{ work: merge([build.work, choices({ base: name, turn: 1, group: group_name, outputs }, step)]), state: Ready({ producer: name }) }
		}
	}

	## Says that the tasks of a build compile code from other people, which these
	## URLs serve. Six then tells the user before it runs them.
	from : Build(a), List(Str) -> Build(a)
	from = |build, urls| { work: build.work.map(|one| { ..one, from: urls }), state: build.state }

	source : Str, Str -> Input
	source = |src, path| Source({ source: src, path, exclude: [] })

	## A directory without the paths in `exclude`, which are relative to it.
	source_without : Str, Str, List(Str) -> Input
	source_without = |src, path, exclude| Source({ source: src, path, exclude })

	## Puts a task's output at `path`, or a file or directory inside it, such as
	## `source/src`. Editing what else is there does not repeat the action.
	artifact : Built, Str, Str -> Input
	artifact = |built, output_name, path| Artifact({ producer: built.producer, output: output_name, path, overlay: Bool.False })

	## Adds the files of an output directory to the directory at `path`.
	overlay : Built, Str, Str -> Input
	overlay = |built, output_name, path| Artifact({ producer: built.producer, output: output_name, path, overlay: Bool.True })

	## Writes `text` at `path`, inside another input if need be.
	text : Str, Str -> Input
	text = |contents, path| Text({ text: contents, path })

	output : Str, Str -> Output
	output = |name, path| { name, path, mount: "", tree: Bool.False }

	## A directory that the tool writes at `mount`, under the inputs.
	mounted : Str, Str -> Output
	mounted = |name, mount| { name, path: name, mount, tree: Bool.False }

	## Like `mounted`, but keeps the directory as it is, such as a
	## `node_modules` full of links, and later actions share it uncopied.
	tree : Str, Str -> Output
	tree = |name, mount| { name, path: name, mount, tree: Bool.True }

	input_path : Str -> Str
	input_path = |path| "/tmp/work/${path}"
	output_path : Str -> Str
	output_path = |path| "/tmp/out/${path}"

	## A word of a shell command.
	quoted : Str -> Str
	quoted = |word| "'${word.replace_each("'", "'\\''")}'"

	## A script for `sh -c` that runs the commands, then keeps those of the
	## paths in its arguments that exist, in the output path `files`.
	keeping : List(Str) -> Str
	keeping = |commands| Str.join_with(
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

	# The rest is for the platform.

	## Waits for nothing. The graph that a choice of it leads to starts with the
	## build's first tasks and reads, even if that can use no data yet.
	later : Build(a) -> Build(a)
	later = |build| { work: [], state: Waiting({ reads: [], origins: [], chooses: Bool.True, parts: [], next: |_| build }) }

	## Another project: the task that fetches its archive, the directory of its
	## plan there, the task that compiles the plan, and the tasks that its
	## builds may use, by the names that they have for them.
	Workspace : { files : Str, directory : Str, plan : Str, uses : List({ name : Str, task : Str }) }

	## Names the build that another project's plan calls `entry`, like `target`.
	## Its tasks read that project's files in place of the user's.
	enter : { name : Str, group : Str, outputs : List(Str), entry : Str, workspace : Workspace } -> Build(Built)
	enter = |{ name, group: group_name, outputs, entry, workspace }| single(name, group_name, [workspace.files, workspace.plan].concat(workspace.uses.map(|use| use.task)), Enter({ entry, outputs, workspace }))

	Data : [Output({ producer : Str, output : Str }), Checkout(Str)]
	State(value, build) : [
		Ready(value),
		Failed(Str),

		## `next` takes the contents of `reads`. Each of `parts` can proceed on
		## its own data, while `next` needs all of it. Without `chooses`, the
		## data only decides the value.
		Waiting({ reads : List(Data), origins : List(Str), chooses : Bool, parts : List(Step), next : (List(Str) -> build) }),
	]

	## A build whose value is only the name of its result, or empty.
	Step := { work : List(Task), state : State(Str, Step) }
	Choice : { base : Str, turn : U64, group : Str, outputs : List(Str) }
	Task : {
		name : Str,
		group : Str,
		deps : List(Str),
		action : [
			Act(Action),
			Fetch({ url : Str, digest : Digest, unpack : Unpack }),
			Choose({ reads : List(Data), origins : List(Str), outputs : List(Str) }),
			Enter({ entry : Str, outputs : List(Str), workspace : Workspace }),
			Aggregate,
		],
		later : [Never, Later(Choice, Step)],

		## What `Build.from` says.
		from : List(Str),
	}

	## The task that waits for a step's data, after one for each part.
	choices : Choice, Step -> List(Task)
	choices = |choice, step| {
		name = if (choice.turn == 1) choice.base else "${choice.base}#${choice.turn.to_str()}"
		(reads, origins, parts) = match step.state {
			Waiting(wait) => (wait.reads, wait.origins, wait.parts)
			_ => ([], [], [])
		}
		parts.map_with_index(
			|part, i| choices({ base: "${name}/${i.to_str()}", turn: 1, group: choice.group, outputs: [] }, part),
		).join().append({
			name,
			group: choice.group,
			deps: [],
			action: Choose({ reads, origins, outputs: choice.outputs }),
			later: Later(choice, step),
			from: [],
		})
	}
}

single : Str, Str, List(Str), _ -> Build(Build.Built)
single = |name, group, deps, action| { work: [{ name, group, deps, action, later: Never, from: [] }], state: Ready({ producer: name }) }

waiting : Build.Data, (Str -> Try(a, Str)) -> Build(a)
waiting = |data, decode| {
	work: [],
	state: Waiting({
		reads: [data],
		origins: [],
		chooses: Bool.False,
		parts: [],
		next: |texts| match texts.map_try(decode) {
			Ok([value]) => Build.ready(value)
			Ok(_) => Build.fail("a read got the wrong data")
			Err(message) => Build.fail(message)
		},
	}),
}

erase : Build(a), (a -> Str) -> Build.Step
erase = |build, name| {
	state = match build.state {
		Ready(value) => Ready(name(value))
		Failed(message) => Failed(message)
		Waiting(wait) => Waiting({ reads: wait.reads, origins: wait.origins, chooses: wait.chooses, parts: wait.parts, next: |texts| erase((wait.next)(texts), name) })
	}
	{ work: build.work, state }
}

## Each use of a waiting build repeats its reads, so nested joins can double
## them. The executor cannot stop that growth, which happens in this process.
max_reads : U64
max_reads = 16384

## Joins builds. Those that wait become parts, once: a part follows its build
## to the end, so the join only repeats it to learn its value.
gather : List(Build(a)), Bool -> Build(List(a))
gather = |builds, split| {
	work = merge(builds.map(|build| build.work))
	waits = builds.map(
		|build| match build.state {
			Waiting(wait) => [{ build, wait }]
			_ => []
		},
	).join()
	alone = waits.len() == 1
	failures = builds.map(
		|build| match build.state {
			Failed(message) => [message]
			_ => []
		},
	).join()
	values = builds.map(
		|build| match build.state {
			Ready(value) => [value]
			_ => []
		},
	).join()
	state = match failures {
		[message, ..] => Failed(message)
		[] if waits.is_empty() => Ready(values)
		[] if waits.fold(0, |count, { wait, .. }| count + wait.reads.len()) > max_reads => Failed("a build waits for more than ${max_reads.to_str()} reads; name the builds it repeats with Build.target")
		_ => Waiting({
			reads: waits.map(|{ wait, .. }| wait.reads).join(),
			origins: waits.map(|{ wait, .. }| wait.origins).join(),
			parts: if (!split) [] else if (alone) waits.map(|{ wait, .. }| wait.parts).join() else waits.keep_if(|{ wait, .. }| wait.chooses).map(|{ build, .. }| erase(build, |_| "")),
			chooses: waits.any(|{ wait, .. }| wait.chooses),
			next: |texts| gather(advance(builds, texts), split and alone),
		})
	}
	{ work, state }
}

## Hands each waiting build its share of the data. The others have already
## contributed their tasks.
advance : List(Build(a)), List(Str) -> List(Build(a))
advance = |builds, texts| builds.fold(
	{ done: [], rest: texts },
	|{ done, rest }, build| match build.state {
		Waiting(wait) => {
			count = wait.reads.len()
			{ done: done.append((wait.next)(rest.take_first(count))), rest: rest.drop_first(count) }
		}
		state => { done: done.append({ work: [], state }), rest }
	},
).done

## Collects tasks, keeping one of each. Different tasks with one name both
## stay, and the executor refuses them.
merge : List(List(Build.Task)) -> List(Build.Task)
merge = |lists| match lists.drop_if(|list| list.is_empty()) {
	[] => []
	[only] => only
	several => several.join().fold(
		{ tasks: [], names: Dict.empty() },
		|{ tasks, names }, new| match names.get(new.name) {
			Ok(old) if old.group == new.group and old.deps == new.deps and old.action == new.action and old.from == new.from => { tasks, names }
			_ => { tasks: tasks.append(new), names: names.insert(new.name, new) }
		},
	).tasks
}
