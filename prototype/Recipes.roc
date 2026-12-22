# The packages of this checkout, which plan.roc builds.
import pf.Recipe

Recipes := [].{
	all : Str -> List(Recipe)
	all = |target| [
		text("config", "1.0.0", "config.c"),
		text("goodbye", "1.0.0", "message.c"),
		text("world", "0.2.3", "message.c"),
		Recipe.new({
			name: "hello",
			version: "1.2.0",
			directory: "packages/hello",
			discover: With(zig(["-E", "-P", "-DSCAN"], "message.c", "deps.json")),
			build: zig(["-E", "-P"], "message.c", "result"),
		}),
		Recipe.new({
			name: "welcome",
			version: "1.0.0",
			directory: "packages/welcome",
			needs: [{ name: "config", version: "1.0.0" }],
			discover: With(zig(["-E", "-P", "-DSCAN"], "main.c", "deps.json")),
			build: zig(["-target", target], "main.c", "result"),
		}),
	]
}

# A package whose result is preprocessed text.
text : Str, Str, Str -> Recipe
text = |name, version, file| Recipe.new({ name, version, directory: "packages/${name}", build: zig(["-E", "-P"], file, "result") })

zig : List(Str), Str, Str -> Recipe.Command
zig = |flags, file, output| {
	argv: ["/zig", "cc"].concat(flags).concat([file, "-o", "/tmp/out/${output}"]),
	env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
	sources: [file],
}
