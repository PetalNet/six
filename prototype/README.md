# Zig + Roc package-action spike (throwaway)

Question: can a pure, inferred Roc plan describe a package action that Zig
executes from **declared workspace inputs only**, without taking over native
Cargo workflows? This is a deliberately small Linux x86-64 spike.

Install [Zig 0.16.0](https://ziglang.org/download/),
[Roc nightly-2026-09-12-220fd47](https://github.com/roc-lang/nightlies/releases/tag/nightly-2026-09-12-220fd47),
Cargo/Rust, and bubblewrap (`bwrap`). Then, from the repository root:

```sh
bash prototype/run.sh          # build or reuse the runtime binary
bash prototype/run.sh docs     # build server prerequisite; print docs task graph
bash prototype/run.sh probe    # expected failure: undeclared private.txt
cargo install --path prototype/demo --root /tmp/six-demo-install --offline
```

The first run downloads the pinned [Zig-hosted Roc platform
bundle](https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/tag/1.0.0)
to ignored `.platform/`. Compiled programs, work directories, JSON plan, and
cached artifacts live in ignored `.out/`. [`plan.roc`](plan.roc) defines a pure
task graph with explicit source paths and build/host/target roles. Its only
effectful function prints the plan. [`engine.zig`](engine.zig) selects the
group and its prerequisite closure, then runs package actions via offline Cargo
inside bubblewrap with network disabled. Only listed project files appear at
`/work`; the output is copied into `.out/store/<input-key>/six-demo`. The key
includes the selected inputs' paths and contents, action parameters, and
Cargo/Rust version strings. Docs and test tasks are graph-only placeholders:
they are **not** executed. This graph is not generated CI configuration.

[`demo`](demo/) remains a normal Cargo package. Its `probe` feature makes
`build.rs` read `private.txt`. Native Cargo succeeds because the file exists;
the isolated package action fails because it is not a declared input. Editing
`demo/unrelated.txt` leaves the action key unchanged; editing the declared
`demo/src/message.txt` gives a new key and a new binary.

**Not fully hermetic yet:** the sandbox read-only binds the host's `/usr`,
`/lib`, and `/lib64` as its toolchain/runtime, and the key includes only tool
*version strings*, not those trees' contents. This demonstrates source-input
isolation, not portable, reproducible package builds. There is no dependency
resolution, scoped lockfile, cross-compilation, real docs/test execution,
remote execution, OS activation, or CI emitter. The JSON encoder supports only
fixed example labels; the Roc-to-Zig boundary is a subprocess, not an embedded
compiler. Pinning the toolchain closure is the next hermeticity problem.
