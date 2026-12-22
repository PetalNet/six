## How to build one release of one of Six's own packages. A repository lists its
## recipes in `Recipes.roc`, whose `all` takes the target, such as
## `x86_64-linux-musl`:
##
## ```roc
## import pf.Recipe
##
## Recipes := [].{
## 	all : Str -> List(Recipe)
## 	all = |target| [
## 		Recipe.new({
## 			name: "app",
## 			version: "1.0.0",
## 			build: {
## 				argv: ["/zig", "cc", "-target", target, "app.c", "-o", "/tmp/out/result"],
## 				env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
## 				sources: ["app.c"],
## 			},
## 		}),
## 	]
## }
## ```
Recipe := {
	name : Str,

	## Three numbers, such as `1.2.3`.
	version : Str,

	## Where the package's own files are, relative to its repository, or to the
	## directory that a plan names in another one.
	directory : Str ?? "",

	## The packages that both commands can use, each at `deps/NAME`, with
	## versions such as `1.2.3` or `^1.2.3`.
	needs : List({ name : Str, version : Str }) ?? [],
	downloads : List(Recipe.Download) ?? [],

	## Local directories that downloads replace.
	ignore : List(Str) ?? [],

	## A command that finds more `needs` once the ones above are built. It writes
	## them to `/tmp/out/deps.json`, as in `[{"name": "world", "version": "^0.2.0"}]`.
	discover : [Nothing, With(Recipe.Command)] ?? Nothing,

	## Writes the package to `/tmp/out/result`, a file or a directory.
	build : Recipe.Command,
}.{
	Command := {
		## A lock of the package's repository, or one that Six carries. Packages of
		## other projects can use only the latter.
		toolchain : Str ?? "bootstrap.lock",
		argv : List(Str),
		env : List({ name : Str, value : Str }) ?? [],

		## The package's files and directories, and its downloads, that the command
		## reads.
		sources : List(Str) ?? [],

		## Saves what the command prints instead of a file.
		stdout : Bool ?? Bool.False,

		## A directory to save instead of `/tmp/out/result`.
		output : Str ?? "",
	}.{
		encoder_for : _
		parser_for : _
	}

	## A file for `path`, or with `TarGz`, a directory, without the first `strip`
	## parts of each path in the archive.
	Download := {
		path : Str,
		url : Str,
		digest : [Sha256(Str), Integrity(Str)],
		unpack : [File, TarGz({ strip : U8 })] ?? File,
	}.{
		encoder_for : _
		parser_for : _
	}

	encoder_for : _
	parser_for : _

	## Fills in what a recipe leaves out, so that a list can hold different ones.
	new : Recipe -> Recipe
	new = |recipe| recipe

	## Does the same for a download.
	download : Download -> Download
	download = |one| one
}
