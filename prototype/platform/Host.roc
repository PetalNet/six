import Build

## Private, structured in-process interface to the Zig host.
Host := [].{
	execute! : List(Build.Task) => I32
}
