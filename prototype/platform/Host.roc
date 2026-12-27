import Build

## Private, structured interface to the Zig host, which hands the plan to the executor.
Host := [].{
	Task : {
		name : Str,
		group : Str,
		deps : List(Str),
		action : [
			Run({ toolchain : Str, argv : List(Str), env : List(Build.Env), inputs : List(Build.Input), outputs : List(Build.Output), stdout : Str, directory : Str, state : Str, again : List(Str) }),
			Fetch({ url : Str, digest : Str, unpack : Str, strip : U8 }),
			Aggregate,
		],

		## Whether the action writes graph.json. The chosen graph's result must
		## supply the outputs in `expands` and may fetch from `origins`.
		chooses : Bool,
		expands : List(Str),
		origins : List(Str),
		from : List(Str),
		quiet : Bool,

		## Another project whose plan chooses the graph, or empty names.
		workspace : Build.Workspace,
	}

	## What the build is for, the choices on the way to the graph being chosen,
	## and all the data they read, in order.
	Trail : { target : Str, names : List(Str), data : List(Str) }

	## The prebuilt results that a plan offers, or an empty `from`.
	Offer : { from : Str, github : U64, workflow : Str, ref : Str }

	## `result` is empty when nothing uses the graph's outputs.
	Graph : { tasks : List(Task), result : Str, offer : Offer }

	## No names means the whole plan was requested.
	trail! : {} => Trail
	configure! : Graph => I32
	fail! : Str => I32

	## Replays the choices in `trail`, starting from the plan. Only the
	## functions on that path run, each with the data it read before.
	graph : List(Build(Build.Built)), Offer, Trail -> Try(Graph, Str)
	graph = |plan, offer, trail| {
		whole = Build.supply(Build.all(plan), trail.target)
		start = match whole.state {
			Ready(_) => { tasks: whole.work, result: "", path: [], data: trail.data, seen: Dict.empty() }
			Failed(message) => {
				return Err(message)
			}
			_ => {
				return Err("the plan has a build that waits for data; name it with Build.target")
			}
		}
		end = trail.names.fold_try(
			start,
			|{ tasks, path, data, seen, .. }, name| match tasks.find_first(|task| task.name == name) {
				Ok({ action: Choose({ reads, .. }), later: Later(choice, step), .. }) => {
					count = reads.len()
					chosen = resume(choice, step, data.take_first(count), trail.target)?
					Ok({ tasks: chosen.tasks, result: chosen.result, path: path.append({ name, reads }), data: data.drop_first(count), seen: remember(seen, tasks, path) })
				}
				_ => Err("${name} does not choose tasks")
			},
		)?
		paths = remember(end.seen, end.tasks, end.path)
		Ok({ tasks: end.tasks.map(|task| lower(trail.target, paths.get(task.name) ?? end.path, task)), result: end.result, offer })
	}
}

## The graph that a step leads to, given the data it waits for. More reads
## become another choice, which stands for the rest.
resume : Build.Choice, Build.Step, List(Str), Str -> Try({ tasks : List(Build.Task), result : Str }, Str)
resume = |choice, step, data, target| {
	after = Build.supply_step(
		match step.state {
			Waiting(wait) => (wait.next)(data)
			# Its tasks stand beside the choice.
			state => { work: [], state }
		},
		target,
	)
	match after.state {
		Ready(result) => Ok({ tasks: after.work, result })
		Failed(message) => Err(message)
		_ => {
			waiting = Build.choices({ ..choice, turn: choice.turn + 1 }, after)
			result = waiting.last().map_ok(|task| task.name) ?? ""
			Ok({ tasks: after.work.concat(waiting), result })
		}
	}
}

Path : List({ name : Str, reads : List(Build.Data) })

## Where each choice was first mentioned. A graph that repeats a choice from an
## enclosing one must describe the same task, so it uses the same path.
remember : Dict(Str, Path), List(Build.Task), Path -> Dict(Str, Path)
remember = |seen, tasks, path| tasks.fold(
	seen,
	|paths, task| match task.action {
		Choose(_) if !paths.contains(task.name) => paths.insert(task.name, path)
		_ => paths
	},
)

# Functions cannot leave this process, so a choice becomes an action that runs
# this same program again on the data that led to it.
lower : Str, Path, Build.Task -> Host.Task
lower = |target, path, task| {
	run = |spec, { stdout, directory, state, again }| Run({ toolchain: spec.toolchain, argv: spec.argv, env: spec.env, inputs: spec.inputs, outputs: spec.outputs, stdout, directory, state, again })
	usual = { stdout: "", directory: "", state: "", again: [] }
	here = { files: "", directory: "", plan: "", uses: [] }
	plain = |action| { action, chooses: Bool.False, expands: [], origins: [], deps: task.deps, workspace: here }
	expand = |inputs| run(
		{
			toolchain: "bootstrap.lock",
			argv: [Build.input_path("six-configure"), "--expand", Build.output_path("graph.json")],
			env: [],
			inputs: inputs.append(Build.text(target, "target")),
			outputs: [Build.output("graph.json", "graph.json")],
		},
		usual,
	)
	lowered = match task.action {
		Aggregate => plain(Aggregate)
		Act(Run(spec)) => plain(run(spec, usual))
		Act(RunAgain(spec)) => plain(run(spec, { ..usual, state: spec.state, again: spec.again }))
		Act(Capture({ toolchain, argv, env, inputs, output })) => plain(
			run({ toolchain, argv, env, inputs, outputs: [Build.output(output, output)] }, { ..usual, stdout: output }),
		)
		Act(RunIn(spec)) => plain(run({ ..spec, outputs: spec.outputs.append(Build.output(spec.stdout, spec.stdout)) }, { ..usual, stdout: spec.stdout, directory: spec.directory }))
		Fetch({ url, digest: expected, unpack }) => {
			digest = match expected {
				Sha256(hex) => "sha256:${hex}"
				Sha512(hex) => "sha512:${hex}"
				Integrity(text) => text
				Locked => "locked"
			}
			match unpack {
				File => plain(Fetch({ url, digest, unpack: "", strip: 0 }))
				TarGz({ strip }) => plain(Fetch({ url, digest, unpack: "tar.gz", strip }))
			}
		}
		Choose({ reads: own, origins, outputs }) => {
			whole = path.append({ name: task.name, reads: own })
			reads = whole.map(|step| step.reads).join()
			data = reads.map_with_index(
				|read, i| match read {
					Output({ producer, output }) => Artifact({ producer, output, path: "data/${i.to_str()}", overlay: Bool.False })
					Checkout(source) => Build.source(source, "data/${i.to_str()}")
				},
			)
			{
				action: expand([Build.source(".out/six-configure", "six-configure")].concat(whole.map_with_index(|{ name, .. }, i| Build.text(name, "names/${i.to_str()}"))).concat(data)),
				chooses: Bool.True,
				expands: outputs,
				origins,
				deps: reads.map(
					|read| match read {
						Output({ producer, .. }) => [producer]
						Checkout(_) => []
					},
				).join(),
				workspace: here,
			}
		}
		Enter({ entry, outputs, workspace }) => {
			action: expand([Build.artifact({ producer: workspace.plan }, "six-configure", "six-configure"), Build.text(entry, "names/0")]),
			chooses: Bool.True,
			expands: outputs,
			origins: [],
			deps: task.deps,
			workspace,
		}
	}
	{
		name: task.name,
		group: task.group,
		deps: lowered.deps,
		action: lowered.action,
		chooses: lowered.chooses,
		expands: lowered.expands,
		origins: lowered.origins,
		from: task.from,
		quiet: task.quiet,
		workspace: lowered.workspace,
	}
}
