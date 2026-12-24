# The packages of this checkout, which plan.roc builds and exports.
import pf.Build
import pf.Package
import pf.Zig

Packages := [].{
	all : List(Package)
	all = [
		text("config", "1.0.0", "config.c"),
		text("goodbye", "1.0.0", "message.c"),
		text("world", "0.2.3", "message.c"),
		Package.new({
			name: "hello",
			version: "1.2.0",
			discover: With(|_| scan("hello", "message.c", [])),
			build: |needed| zig("hello", ["-E", "-P"], "message.c", needed),
		}),
		Package.new({
			name: "welcome",
			version: "1.0.0",
			needs: [Package.require("config", "1.0.0")],
			discover: With(|needed| scan("welcome", "main.c", needed)),
			build: |needed| Build.targeted.and_then(|target| zig("welcome", ["-target", Zig.triple(target)], "main.c", needed)),
		}),
	]
}

# A package whose result is preprocessed text.
text : Str, Str, Str -> Package
text = |name, version, file| Package.new({ name, version, build: |needed| zig(name, ["-E", "-P"], file, needed) })

# What the preprocessor finds that a package needs.
scan : Str, Str, Package.Needed -> Build(List(Package.Requirement))
scan = |name, file, needed| zig("${name}:scan", ["-E", "-P", "-DSCAN"], file, needed).and_then(
	|built| Build.read(
		built,
		"result",
		|found| {
			parsed : Try(List(Package.Requirement), _)
			parsed = Json.parse(found)
			parsed.map_err(|InvalidJson(reason)| "${file}: ${reason}")
		},
	),
)

zig : Str, List(Str), Str, Package.Needed -> Build(Build.Built)
zig = |name, flags, file, needed| {
	action = Run({
		toolchain: "bootstrap.lock",
		argv: ["/zig", "cc"].concat(flags).concat([file, "-o", Build.output_path("result")]),
		env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
		inputs: [Build.source("packages/${name.drop_suffix(":scan")}/${file}", file)].concat(needed.map(|one| Build.artifact(one.built, "result", "deps/${one.name}"))),
		outputs: [Build.output("result", "result")],
	})
	(if (flags.contains("-E")) Build.ready(action) else Zig.with_libc(action, flags)).and_then(|chosen| Build.task("//${name}", "package", chosen))
}
