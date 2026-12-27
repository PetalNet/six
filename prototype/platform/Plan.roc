import Build
import Ci
import Package

## What a repository builds and checks. Annotate a plan with `plan : Plan`, so
## that it can leave out the fields it does not use.
Plan := {
	## `six build GROUP` builds those of a group, and `six build` those of
	## `runtime`, or all outputs if there is no such group.
	outputs : List(Build(Build.Built)) ?? [],

	## A workflow, such as
	## `Ci.workflow("ci", { on: [PullRequest], jobs: [Ci.job("lint", [lint])] })`,
	## runs when `six build` names it or one of its jobs, and when `six ci` names
	## one of its triggers.
	workflows : List(Ci.Workflow) ?? [],

	## The packages that other repositories can use from this one. Its own
	## outputs use them through `Package.resolve`.
	exports : List(Package) ?? [],

	## Where others download what this repository built already, and who signs
	## it. Six asks its users before it trusts that. `six export` writes the
	## results.
	prebuilt : [Nothing, At(Plan.Prebuilt)] ?? Nothing,
}.{
	Prebuilt : {
		## A registry and a name there, such as `ghcr.io/acme/tools/six`.
		from : Str,

		## The permanent number of the repository on GitHub.
		github : U64,

		## The workflow that signs, such as `acme/six/.github/workflows/publish.yml`.
		workflow : Str,

		## The branch or tag that it publishes, such as `refs/heads/main`.
		ref : Str,
	}

	## What a plan offers, for the platform. `from` is empty if that is nothing.
	offer : Plan -> Prebuilt
	offer = |{ prebuilt, .. }| match prebuilt {
		At(offered) => offered
		Nothing => { from: "", github: 0, workflow: "", ref: "" }
	}

	## What a request that starts with `name` is about: a package, for another
	## project's plan, or this plan's own builds.
	entries : Plan, Str, Str -> List(Build(Build.Built))
	entries = |{ outputs, workflows, exports, .. }, name, target| if name.starts_with(Package.entry_prefix) {
		Package.entries(exports, name)
	} else {
		known = |all| all.map(|build| Build.supply(build, target))
		builds({ outputs: known(outputs), workflows: workflows.map(|workflow| { ..workflow, jobs: workflow.jobs.map(|job| { ..job, runs: known(job.runs) }) }), exports })
	}

	## Every build of a plan, for the platform.
	builds : Plan -> List(Build(Build.Built))
	builds = |{ outputs, workflows, .. }| match clash(outputs, workflows) {
		Ok(message) => [Build.fail(message)]
		Err(_) => outputs.concat(everything(outputs, workflows)).concat(workflows.map(start)).concat(events(workflows))
	}
}

## The group `runtime`, for a plan that says nothing about it.
everything : List(Build(Build.Built)), List(Ci.Workflow) -> List(Build(Build.Built))
everything = |outputs, workflows| {
	named = outputs.any(|{ work, .. }| work.any(|task| task.group == "runtime")) or workflows.any(|{ name, .. }| name == "runtime")
	if (named or outputs.is_empty()) [] else [Build.all(outputs).and_then(|built| Build.group("//outputs", "runtime", built))]
}

start : Ci.Workflow -> Build(Build.Built)
start = |{ name: workflow, jobs, .. }| Build.all(jobs.map(|{ name, runs }| run("${workflow}/${name}", runs))).and_then(|built| Build.group("//${workflow}", workflow, built))

## A build that waits for data needs a target to choose its tasks. Each gets its
## own, since two may choose different tasks of one name, as `cargo build` and
## `cargo test` do for a crate that they compile with different features.
run : Str, List(Build(Build.Built)) -> Build(Build.Built)
run = |job, runs| Build.all(
	runs.map_with_index(
		|build, i| match build.state {
			Waiting(_) => Build.target({ name: "//${job}/${i.to_str()}", group: job, outputs: [] }, build)
			_ => build
		},
	),
).and_then(|built| Build.group("//${job}", job, built))

## A group for each trigger, which `six ci` builds and `six` does not list.
events : List(Ci.Workflow) -> List(Build(Build.Built))
events = |workflows| workflows.map(|{ on, .. }| on).join().fold(
	[],
	|seen, trigger| if (seen.contains(trigger)) seen else seen.append(trigger),
).map(
	|trigger| {
		event = match trigger {
			Push(branch) => "on:push ${branch}"
			PullRequest => "on:pull_request"
			Schedule(cron) => "on:schedule ${cron}"
		}
		Build.group("//${event}", event, workflows.keep_if(|{ on, .. }| on.contains(trigger)).map(|{ name, .. }| { producer: "//${name}" }))
	},
)

## Two things of one name would both run when a build names either.
clash : List(Build(Build.Built)), List(Ci.Workflow) -> Try(Str, [NoClash])
clash = |outputs, workflows| {
	twice = |names| names.find_first(|name| names.count_if(|other| other == name) > 1)
	messages = workflows.map(
		|{ name, jobs, .. }| match twice(jobs.map(|job| job.name)) {
			Ok(job) => ["the workflow ${name} has two jobs named ${job}"]
			Err(_) if outputs.any(|{ work, .. }| work.any(|task| task.group == name)) => ["the workflow ${name} has the name of a group in outputs"]
			Err(_) => []
		},
	).join()
	match twice(workflows.map(|workflow| workflow.name)) {
		Ok(name) => Ok("the plan has two workflows named ${name}")
		Err(_) => messages.first().map_err(|_| NoClash)
	}
}
