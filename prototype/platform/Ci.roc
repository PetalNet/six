import Build

## The checks that a plan runs, for CI and for you: a workflow runs its jobs.
Ci := [].{

	## Builds that pass or fail together. `six build ci/lint` runs the job `lint`
	## of the workflow `ci`.
	Job := { name : Str, runs : List(Build(Build.Built)) }

	## A push to a branch, any pull request, or the times of a cron expression,
	## such as `Schedule("0 6 * * *")`.
	Trigger : [Push(Str), PullRequest, Schedule(Str)]

	## `six build NAME` runs every job. `six ci` does too, when CI gives it an
	## event in `on`.
	Workflow := { name : Str, on : List(Trigger), jobs : List(Job) }

	job : Str, List(Build(Build.Built)) -> Job
	job = |name, runs| { name, runs }

	workflow : Str, { on : List(Trigger), jobs : List(Job) } -> Workflow
	workflow = |name, { on, jobs }| { name, on, jobs }
}
