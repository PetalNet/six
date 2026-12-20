## Pure build values. The platform owns evaluation and execution.
Build := [].{
	Env : { name : Str, value : Str }
	Output : { name : Str, path : Str }
	Input : [
		Source({ source : Str, path : Str }),
		Artifact({ producer : Str, output : Str, path : Str }),
	]
	Action : [
		Run({ toolchain : Str, argv : List(Str), env : List(Env), inputs : List(Input), outputs : List(Output) }),
		Aggregate(List(Str)),
	]
	Task : {
		name : Str,
		group : Str,
		build : Str,
		host : Str,
		target : Str,
		deps : List(Str),
		action : Action,
	}

	source : Str, Str -> Input
	source = |src, path| Source({ source: src, path })

	artifact : Task, Str, Str -> Input
	artifact = |producer, output_name, path| Artifact({ producer: producer.name, output: output_name, path })

	output : Str, Str -> Output
	output = |name, path| { name, path }

	input_path : Str -> Str
	input_path = |path| "/tmp/work/${path}"
	output_path : Str -> Str
	output_path = |path| "/tmp/out/${path}"

	task : Str, Str, Action -> Task
	task = |name, group_name, action| {
		deps = match action {
			Aggregate(names) => names
			Run(spec) => spec.inputs.map(
				|input| match input {
					Source(_) => []
					Artifact(ref) => [ref.producer]
				},
			).join()
		}
		{ name, group: group_name, deps, action, build: "linux-x86_64", host: "linux-x86_64", target: "linux-x86_64" }
	}

	group : Str, Str, List(Task) -> Task
	group = |name, group_name, dependencies| task(name, group_name, Aggregate(dependencies.map(|dep| dep.name)))
}
