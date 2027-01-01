"""Mutation check of the expects in Graph.roc and of tests/tools.sh: applies one wrong change at a time to a copy and says whether the tests still pass.
usage: python3 mut/run.py   (needs roc on PATH and TMPDIR set as in the README)"""
import os, shutil, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__))
base = os.path.join(here, '..', 'unit')
work = os.path.join(here, 'work')
graph2 = [
 ('lto: when_needed always both', 'if types.all(|t| t == "dylib") "object" else "both"', 'if types.all(|t| t == "dylib") "both" else "both"'),
 ('profile: rpath and strip dropped', 'if u.rpath == "true" ["-C", "rpath"] else [],\n\t\t\tif strip != "" and strip != "none" ["-C", "strip=${strip}"] else [],', 'if u.rpath == "never" ["-C", "rpath"] else [],\n\t\t\tif strip == "never" ["-C", "strip=${strip}"] else [],'),
 ('profile: split-debuginfo and debuginfo dropped', 'if debug ["-C", "debuginfo=${u.debuginfo}"] else [],\n\t\t\tif debug and u.split != "" ["-C", "split-debuginfo=${u.split}"] else [],', 'if debug and u.split == "never" ["-C", "split-debuginfo=${u.split}"] else [],'),
 ('roles: every target gets the -l flags', 'if library or !p.library ["libs"] else [],', 'if library or !p.library or Bool.True ["libs"] else [],'),
 ('CARGO_BIN_NAME never set', 'if u.kind == "bin" or (u.kind == "example" and executable) {', 'if u.kind == "never" {'),
 ('CARGO_TARGET_TMPDIR never set', 'if u.kind == "test" or u.kind == "bench" {\n\t\t\t$env = $env.append(("CARGO_TARGET_TMPDIR"', 'if u.kind == "never" {\n\t\t\t$env = $env.append(("CARGO_TARGET_TMPDIR"'),
 ('a test without a harness is compiled with --test all the same', '} else if ctx.project.plain.contains(u.src) {', '} else if ctx.project.plain.contains("never") {'),
 ('the configuration\'s flags do not reach build scripts (CARGO_ENCODED_RUSTFLAGS)', '"-C", "linker-flavor=ld.lld"].concat(ctx.project.flags)', '"-C", "linker-flavor=ld.lld"]'),
 ('the configuration\'s variables do not reach build scripts', 'argv: ["/bin/sh", "/tools/run-script", p.dir, at].concat(told).concat(["--", $program]),\n\t\t\tenv: configured(ctx, $env),', 'argv: ["/bin/sh", "/tools/run-script", p.dir, at].concat(told).concat(["--", $program]),\n\t\t\tenv: $env,'),
 ('a cdylib is not linked (no linker flags)', 'linked = compiler == Rustc and (test or u.types.any(|t| t != "lib" and t != "rlib"))', 'linked = compiler == Rustc and (test or u.types.any(|t| t == "bin"))'),
 ('a macro\'s test program does not get Rust\'s shared library', 'if u.kind == "proc-macro" {\n\t\t\t\t\t# Like the compiler', 'if u.kind == "never" {\n\t\t\t\t\t# Like the compiler'),
 ('clippy checks only crates in test mode', 'if owner(ctx, u.pkg).member and (u.mode == "build" or u.mode == "test") {', 'if owner(ctx, u.pkg).member and (u.mode == "build" or u.mode == "test") and u.kind != "example" and u.kind != "bench" and u.kind != "bin" {'),
 ('a registry crate is compiled without --cap-lints', '["--cap-lints", "allow"]', '["--cap-lints", "warn"]'),
 ('the cfg query keeps debug_assertions for every profile', 'if u.assertions == "true" {', 'if u.assertions != "never" {'),
 ('several F lines: the first one wins instead of the last', '$flags = f.drop_first(1)', '$flags = if $flags.is_empty() f.drop_first(1) else $flags'),
 ('coverage: the report holds every package (no directories passed)', 'Str.join_with(ctx.project.local.map(relative), "\\n")', '""'),
]
graph = [
 ('identity ignores the unit line (features, profile, source, edition)', 'ctx.lto.get(i) ?? "", u.line]', 'ctx.lto.get(i) ?? ""]'),
 ('identity ignores the link-time optimization mode', 'if instrumented(ctx, u) "coverage" else "", ctx.lto.get(i) ?? "", u.line]', 'if instrumented(ctx, u) "coverage" else "", u.line]'),
 ('identity ignores whether a dependency is noprelude and its extern name', '"${d.name}=${$idents.get(d.index) ?? ""}:${if d.noprelude "noprelude" else ""}"', '$idents.get(d.index) ?? ""'),
 ('lto: a test is not treated as a program', 'types = if u.mode == "test" or u.mode == "doctest" ["bin"] else u.types', 'types = u.types'),
 ('lto: a root always starts as bitcode', 'when_needed(u.types)\n\t\t\t} else {\n\t\t\t\t"bitcode"', '"bitcode"\n\t\t\t} else {\n\t\t\t\t"bitcode"'),
 ('lto: a dylib under a bitcode parent keeps the parent mode', '(running or parent == "bitcode") and needs', 'running and needs'),
 ('lto: when_needed always both', 'if types.all(|t| t == "dylib") "object" else "both"', '"both"'),
 ('lto flags: bitcode gives no flag', '["-C", "linker-plugin-lto"]', '[]'),
 ('lto flags: run gives no flag', '["-C", "lto"]', '[]'),
 ('lto flags: off gives only embed-bitcode=no', '["-C", "lto=off", "-C", "embed-bitcode=no"]', '["-C", "embed-bitcode=no"]'),
 ('profile: rpath, strip and split-debuginfo dropped', 'if u.rpath == "true" ["-C", "rpath"] else [],\n\t\t\tif strip != "" and strip != "none" ["-C", "strip=${strip}"] else [],', ''),
 ('profile: panic and codegen-units dropped', 'if u.units != "" ["-C", "codegen-units=${u.units}"] else [],', ''),
 ('inputs: a source directory that holds the package is not mounted', '!unread and (inside(p.dir, path) or (near and (inside(path, p.dir) or !code)))', '!unread and (near and (inside(path, p.dir) or !code))'),
 ('inputs: Cargo.lock and every root file goes to every package (near dropped for non-code)', 'near = !local.any(|other| inside(path, other) and !inside(p.dir, other))', 'near = !local.any(|other| inside(path, other) and !inside(p.dir, other)) or source == "x"'),
 ('roles: every target gets the -l flags', 'if library or !p.library ["libs"] else [],', '["libs"],'),
 ('roles: no bin role', 'if u.kind == "bin" ["bins", "bin=${u.name}"] else [],', ''),
 ('scripts of dependencies are never given to a link', 'if Ok(j) != own and linked {', 'if Ok(j) != own and linked and Bool.False {'),
 ('test run: the build script\'s variables and OUT_DIR are not given', '$scripts = $scripts.concat(["env", "${at}/output"])\n\t\t\t\t\t\t$env = $env.append(("OUT_DIR", Text.quote("${at}/out")))', '$scripts = $scripts'),
 ('build script: DEP_ files of dependencies not passed', 'told = $deps.sort_with(Text.compare).join_map(|dep| ["dep"].concat(dep.split_on("\\t")))', 'told = $deps.keep_if(|_| Bool.False)'),
 ('coverage: the report step drops every program', 'argv: ["/bin/sh", "/tools/lcov", "/tmp/out/${report}", $dir, Str.join_with(ctx.project.local.map(relative), "\\n")].concat($programs.map(|file| "bin/${file}")),', 'argv: ["/bin/sh", "/tools/lcov", "/tmp/out/${report}", $dir],'),
 ('coverage: no instrumentation flags', 'if instrumented(ctx, u) ["-C", "instrument-coverage", "--cfg", "coverage"] else [],', ''),
 ('clippy: packages of the project outside the workspace also get -D warnings', 'if compiler == Clippy and p.member ["-D", "warnings"] else []', 'if compiler == Clippy ["-D", "warnings"] else []'),
 ('format: rustfmt runs without --check', '"/bin/rustfmt --check --edition', '"/bin/rustfmt --edition'),
 ('proc-macro: no --extern proc_macro', 'host = if u.kind == "proc-macro" ["--extern", "proc_macro", "-C", "prefer-dynamic"] else []', 'host = if u.kind == "nothing" ["--extern", "proc_macro"] else []'),
 ('CARGO_BIN_NAME and CARGO_TARGET_TMPDIR never set', 'if u.kind == "bin" or (u.kind == "example" and executable) {', 'if Bool.False {'),
 ('PROFILE is always debug', 'profile = if at(18) == "dev" or at(18) == "test" "debug" else "release"', 'profile = if at(18) != "" "debug" else "release"'),
]
tools = [
 ('with-scripts: file patterns are expanded (no set -f)', 'with-scripts', 'set -f\n', ''),
 ('with-scripts: -Wl, is split only at the first comma', 'with-scripts', 'for part in ${1#-Wl,}; do add -C; add "link-arg=$part"; done', 'add -C; add "link-arg=${1#-Wl,}"'),
 ('with-scripts: rustc-link-arg-cdylib (the newer spelling) ignored', 'with-scripts', 'own:cargo:rustc-link-arg-cdylib=*|own:cargo:rustc-cdylib-link-arg=*)', 'own:cargo:rustc-cdylib-link-arg=*)'),
 ('with-scripts: a dependency\'s rustc-link-search ignored', 'with-scripts', 'own:cargo:rustc-link-search=*|link:cargo:rustc-link-search=*)', 'own:cargo:rustc-link-search=*)'),
 ('with-scripts: the new spelling cargo:: is ignored for everything', 'with-scripts', 'case $line in cargo::*) line=cargo:${line#cargo::} ;; esac', ':'),
 ('run-script: a failing script still succeeds when it printed nothing', 'run-script', '"$@" > "$out/output" || exit', '"$@" > "$out/output"'),
 ('run-script: DEP_ key keeps its hyphens', 'run-script', "tr 'a-z-' 'A-Z_'", "tr 'a-z' 'A-Z'"),
]
def roc(path):
    r = subprocess.run(['roc', 'test', 'Graph.roc'], cwd=path, capture_output=True, text=True)
    return 'passed' in r.stdout + r.stderr and 'failed' not in (r.stdout + r.stderr).lower().replace('0 failed', '')
which = sys.argv[1:] or ['graph', 'tools']
if 'graph' in which:
    for name, old, new in (graph2 if 'two' in which else graph):
        shutil.rmtree(work, ignore_errors=True); shutil.copytree(base, work)
        p = os.path.join(work, 'cargo', 'Graph.roc'); text = open(p).read()
        if old not in text: print('NOT APPLIED', name); continue
        open(p, 'w').write(text.replace(old, new, 1))
        r = subprocess.run(['roc', 'test', 'Graph.roc'], cwd=os.path.join(work, 'cargo'), capture_output=True, text=True)
        out = (r.stdout + r.stderr).strip().split('\n')[-1]
        print(('STILL PASSES' if r.returncode == 0 else 'caught      '), name, '|', out[:70], flush=True)
if 'tools' in which:
    for name, tool, old, new in tools:
        shutil.rmtree(work, ignore_errors=True); shutil.copytree(base, work)
        p = os.path.join(work, 'cargo', 'tools', tool); text = open(p).read()
        if old not in text: print('NOT APPLIED', name); continue
        open(p, 'w').write(text.replace(old, new, 1))
        r = subprocess.run(['sh', 'tests/tools.sh'], cwd=os.path.join(work, 'cargo'), capture_output=True, text=True)
        print(('STILL PASSES' if r.returncode == 0 else 'caught      '), name, flush=True)
shutil.rmtree(work, ignore_errors=True)
