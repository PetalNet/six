import pf.Build

## The files of [live-bootstrap](https://github.com/fosslinux/live-bootstrap),
## whose steps the plan follows from GNU Mes on.
LiveBootstrap := [].{
	builds : List(Build(Build.Built))
	builds = [source]

	## The file or directory `name` of its tree, such as `steps/make-3.82`, at
	## `path`.
	file : Str, Str -> Build.Input
	file = |name, path| Build.artifact({ producer: "//live-bootstrap:source" }, "source/${name}", path)
}

source : Build(Build.Built)
source = Build.fetch({
	name: "//live-bootstrap:source",
	group: "source",
	url: "https://codeload.github.com/fosslinux/live-bootstrap/tar.gz/390b0f2633f1fbcf0da8120fae580df6ab81e178",
	digest: Locked,
	unpack: TarGz({ strip: 1 }),
})
