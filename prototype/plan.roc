# Throwaway Roc plan frontend. The only effect is printing the pure plan at the boundary.
app [main!] { roc: "nightly-2026-09-12-220fd47", pf: platform ".platform/main.roc" }

import pf.Stdout

task = |name, group, kind, build, host, target, deps| {
    name,
    group,
    kind,
    build,
    host,
    target,
    deps,
}

plan = || [
    task("//lib:core", "runtime", "package", "linux-x86_64", "linux-aarch64", "linux-aarch64", []),
    task("//app:server", "runtime", "package", "linux-x86_64", "linux-aarch64", "linux-aarch64", ["//lib:core"]),
    task("//tools:docgen", "docs", "package", "linux-x86_64", "linux-x86_64", "linux-x86_64", []),
    task("//app:docs", "docs", "task", "linux-x86_64", "linux-x86_64", "linux-x86_64", ["//app:server", "//tools:docgen"]),
    task("//app:test", "test", "task", "linux-x86_64", "linux-x86_64", "linux-x86_64", ["//app:server"]),
]

# All names in this tiny example are fixed labels. A real IR needs an encoder,
# schema version, source spans, and explicit ownership at the host boundary.
encode = |item| {
    dependencies = item.deps.map(|dep| "\"${dep}\"") |> Str.join_with(",")
    "{\"name\":\"${item.name}\",\"group\":\"${item.group}\",\"kind\":\"${item.kind}\",\"build\":\"${item.build}\",\"host\":\"${item.host}\",\"target\":\"${item.target}\",\"deps\":[${dependencies}]}"
}

main! : List(Str) => Try({}, [Exit(I32), StdoutErr(Str), ..])
main! = |_args| {
    items = plan()
    json = items.map(encode) |> Str.join_with(",")
    Stdout.line!("{\"version\":1,\"tasks\":[${json}]}")?
    Ok({})
}
