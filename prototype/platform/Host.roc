import Build

## Private, structured interface to the Zig host, which hands the plan to the executor.
Host := [].{
	configure! : List(Build.Task) => I32
}
