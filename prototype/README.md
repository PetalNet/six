# Zig + Roc package-action spike (throwaway)

Question: can a pure, inferred Roc plan describe a package action that Zig
executes from **explicit inputs only**, without taking over native Cargo
workflows? This is a deliberately small Linux x86-64 spike.

Install [Zig 0.16.0](https://ziglang.org/download/),
[Roc nightly-2026-09-12-220fd47](https://github.com/roc-lang/nightlies/releases/tag/nightly-2026-09-12-220fd47),
bubblewrap (`bwrap`), `skopeo`, and `umoci`. Native Cargo/Rust is optional for
the direct Cargo example. From the repository root:

```sh
bash prototype/run.sh          # build or reuse the runtime binary
bash prototype/run.sh docs     # build server prerequisite; print docs task graph
bash prototype/run.sh probe    # expected failure: undeclared private.txt
cargo install --path prototype/demo --root /tmp/six-demo-install --offline
```

The first run downloads the pinned [Zig-hosted Roc platform
bundle](https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/tag/1.0.0)
and the Linux x86-64 Rust OCI image identified by [`toolchain.lock`](toolchain.lock).
The latter is an explicit, digest-pinned build input, unpacked under ignored
`.out/toolchains/<digest>/`; it is **not** a copy of the machine's `/usr`.
The image download and unpack take substantially more space than this demo.

[`plan.roc`](plan.roc) defines a pure task graph with source paths and
build/host/target roles. Its only effectful function prints the plan.
[`engine.zig`](engine.zig) stores dependency edges as dense integer IDs with
row offsets, and writes a versioned, pointer-free `.out/graph.bin` snapshot.
It reuses that snapshot only for the same Roc plan bytes; this is an analysis
cache, not an action result. The selected group and its prerequisites determine
which package actions run. For the Rust package, bubblewrap mounts the pinned
image read-only as the root, mounts only declared project files under
`/tmp/work`, disables network access, and runs Cargo offline. The output goes
into `.out/store/<input-key>/six-demo`; the key includes the OCI image identity,
declared source paths and contents, and action parameters. No live host `/usr`
is mounted. Docs and test tasks remain graph-only placeholders, **not** executed;
the graph is not generated CI configuration.

[`demo`](demo/) remains a normal Cargo package. Its `probe` feature makes
`build.rs` read `private.txt`. Native Cargo succeeds because the file exists;
the isolated package action fails because it is not a declared input. Editing
`demo/unrelated.txt` leaves the action key unchanged; editing the declared
`demo/src/message.txt` gives a new key and a new binary.

The action is isolated from the host filesystem, but that does not promise
bit-for-bit reproducible output: kernel behavior, CPU, clock, randomness, and
non-deterministic tools still matter. The unpacked local image cache is trusted;
`skopeo` verifies the digest when fetching, but this spike does not audit a
locally modified rootfs on every run. There is no dependency resolution,
scoped package lockfile, cross-compilation, real docs/test execution, remote
execution, OS activation, or CI emitter. The JSON encoder supports only fixed
example labels; the Roc-to-Zig boundary is a subprocess, not an embedded
compiler. Memory-mapping the graph is intentionally deferred: its format is
explicitly serializable without relying on process addresses.
