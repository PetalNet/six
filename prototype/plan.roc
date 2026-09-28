# Throwaway Roc plan frontend. The only effect is printing the pure plan at the boundary.
app [main!] { pf: platform ".platform/main.roc", roc: "nightly-2026-09-12-220fd47" }

import pf.Stdout

task = |name, group, kind, build, host, target, deps, inputs, feature, artifact| {
	name,
	group,
	kind,
	build,
	host,
	target,
	deps,
	inputs,
	feature,
	artifact,
}

sources = ["demo/Cargo.toml", "demo/Cargo.lock", "demo/build.rs", "demo/src/main.rs", "demo/src/message.txt"]

plan = || [
	task("//app:server", "runtime", "package", "linux-x86_64", "linux-x86_64", "linux-x86_64", [], sources, "", "six-demo"),
	task("//app:probe", "probe", "package", "linux-x86_64", "linux-x86_64", "linux-x86_64", [], sources, "probe", "six-demo"),
	task("//tools:docgen", "docs", "task", "linux-x86_64", "linux-x86_64", "linux-x86_64", [], [], "", ""),
	task("//app:docs", "docs", "task", "linux-x86_64", "linux-x86_64", "linux-x86_64", ["//app:server", "//tools:docgen"], [], "", ""),
	task("//app:test", "test", "task", "linux-x86_64", "linux-x86_64", "linux-x86_64", ["//app:server"], [], "", ""),
]

# All names in this tiny example are fixed labels. A real IR needs an encoder,
# schema version, source spans, and explicit ownership at the host boundary.
encode = |item| {
	dependencies = item.deps.map(|dep| "\"${dep}\"") |> Str.join_with(",")
	inputs = item.inputs.map(|input| "\"${input}\"") |> Str.join_with(",")
	"{\"name\":\"${item.name}\",\"group\":\"${item.group}\",\"kind\":\"${item.kind}\",\"build\":\"${item.build}\",\"host\":\"${item.host}\",\"target\":\"${item.target}\",\"deps\":[${dependencies}],\"inputs\":[${inputs}],\"feature\":\"${item.feature}\",\"artifact\":\"${item.artifact}\"}"
}

main! : List(Str) => Try({}, [Exit(I32), StdoutErr(Str), ..])
main! = |_args| {
	items = plan()
	json = items.map(encode) |> Str.join_with(",")
	Stdout.line!("{\"version\":1,\"tasks\":[${json}]}")?
	Ok({})
}
