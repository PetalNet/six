# Zig + Roc action-graph spike (throwaway)

Question: can a pure, inferred Roc plan describe a **generator → compiler**
graph with explicit artifact inputs and granular cache reuse, without taking
over native Cargo workflows? This is a deliberately small Linux x86-64 spike.

Install [Zig 0.16.0](https://ziglang.org/download/),
[Roc nightly-2026-09-12-220fd47](https://github.com/roc-lang/nightlies/releases/tag/nightly-2026-09-12-220fd47),
bubblewrap (`bwrap`), and standard `curl`, `tar`, and `sha256sum` utilities.
Native Cargo/Rust is optional for the direct Cargo example.

In an Amp orb, executable [`.agents/setup`](../.agents/setup) installs these
prerequisites, including native Cargo, and warms the platform and build caches.
It is safe to rerun and requires no secrets or background services.

From the repository root:

```sh
bash prototype/run.sh          # build or reuse the runtime binary
bash prototype/run.sh internal # run just the generator
bash prototype/run.sh docs     # build server prerequisite; print docs task graph
bash prototype/run.sh probe    # expected failure: undeclared private.txt
cargo install --path prototype/demo --root /tmp/six-demo-install --offline
# After building, run the linked app directly without rebuilding the platform:
(cd prototype && .out/six runtime)
```

To keep one executor process alive across source and configuration edits,
start it from `prototype/` (it stays in the foreground; run it in its own
terminal or as a supervised service):

```sh
cd prototype
.out/six-exec serve                   # listens on .out/executor.sock
.out/six runtime                      # evaluate plan.roc, submit it, build
.out/six-exec build runtime           # after a source edit: rebuild the retained plan
roc build plan.roc --output=.out/six && .out/six runtime  # after a plan.roc edit
.out/six-exec status                  # pid, plan generation, request and cache counters
.out/six-exec stop
```

The first run downloads a checksum-pinned [Roc platform template
bundle](https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/tag/1.0.0)
for its Linux-musl CRT and libc archives, the matching compiler's checksum-pinned
Zig glue generator, and five native archives identified by
[`toolchain.lock`](toolchain.lock):
official Rust compiler, Cargo, and standard-library installers, plus Alpine
musl and libgcc runtime packages. Each archive is checked against its pinned
SHA-256 before extraction. The assembled toolchain lives under ignored
`.out/toolchains/<lockfile-sha256>/root/`; neither Docker/OCI nor a copy of the
machine's `/usr` is involved. The toolchain is about 580 MB unpacked.

[`plan.roc`](plan.roc) is a pure application configuration. It imports the
platform's [`Build`](platform/Build.roc) and [`Cargo`](platform/Cargo.roc)
modules and exports a `plan` value—no `main!`, command-line plumbing, JSON
encoder, or stdout handoff. `Cargo.run` and `Cargo.binary` supply Cargo's
command, environment, manifest inputs, and output conventions. `Build.artifact`
refers to a producer's named output; `Build.task` derives prerequisite edges
from those references, so the app does not repeat dependency lists.

The custom [`platform/main.roc`](platform/main.roc) requires
`List(Build.Task)` and hands it to the Zig host through a structured hosted
function. [`host.zig`](host.zig) uses generated ABI layouts, copies values into
Zig-owned storage, and recursively releases the transferred Roc values. Its
Roc allocator checks for leaks on successful and failed builds.
[`run.sh`](run.sh) regenerates glue, builds the host archive, and links it with
the Roc app into **one executable**, `.out/six`, the configurer. It also builds
[`executor.zig`](executor.zig) into a separate static `.out/six-exec`, which
never links the app. Output is human-facing build logging, not a data transport.

## Configuration and execution are separate processes

Borrowing the configurer/maker split from the
[June 30 Zig devlog](https://ziglang.org/devlog/2026/#2026-06-30), `.out/six`
evaluates the pure plan and, when `six-exec serve` is listening on
`.out/executor.sock`, sends the host's copied task values over that private
Unix socket as a **replacement plan** together with the requested group. The
Roc app still never encodes anything; the host serializes its own Zig-owned
copies, made before the Roc values are released. With no executor listening
(including a stale socket left by a killed one), `.out/six` says so and builds
in-process.

The executor validates the whole replacement before adopting it: every
dependency resolves, no cycle exists, and every artifact input names a declared
producer's output. A rejected plan leaves the previous generation in place, so
`six-exec build` keeps working. An identical plan keeps its generation; a
different one reports added, changed, removed, and unchanged tasks. Because
`six-exec build` reuses the retained plan, source edits need no Roc
evaluation; `plan.roc` edits need `roc build` and a resubmission, but the
executor process survives them. Sandboxed tool output is captured to
`.out/work/<key>.log` and forwarded to the client. A failed build, malformed
request, or vanished client is logged and the executor serves the next request;
a build whose client disconnects still runs to completion and fills the cache.

The runtime selection executes two independently cached actions:

```text
demo/src/message.txt + generator sources
                 │
                 ▼
        //app:generate (uppercase text)
                 │ named output: message
                 ▼
        //app:server (Cargo compile) + demo sources
                 │
                 ▼
              six-demo
```

[`engine.zig`](engine.zig) stores dependency edges as dense integer IDs with
row offsets, and writes a versioned, pointer-free `.out/graph.bin` snapshot.
It reuses that snapshot only for the same declared plan values; this is an
analysis cache, not an action result. The selected group and its prerequisites
determine which actions run. For each action, bubblewrap mounts the pinned toolchain tree
read-only as the root, mounts only declared source files and dependency outputs
under `/tmp/work`, disables network access, clears the ambient environment, and
runs the declared command. Every miss gets fresh output scratch space. Only
named outputs are copied into `.out/store/<input-key>/<output-name>`; a completion
receipt is written after successful execution and output collection. This is
not a hardened concurrent or atomic store.

The key includes the task/action specification, toolchain lockfile, a versioned
execution policy, and framed bytes of each source or dependency artifact. A
consumer hashes the **artifact bytes it uses**, not its producer's action key
or unrelated graph nodes. Artifact inputs must name outputs of explicit
prerequisites. No live host `/usr` is mounted. Docs and test tasks remain
graph-only placeholders, **not** executed; this is not generated CI configuration.

[`demo`](demo/) remains a normal Cargo package. Its `probe` feature makes
`build.rs` read `private.txt`. Native Cargo succeeds because the file exists;
the isolated action fails because it is not a declared input. Native Cargo
generates uppercase text locally in `build.rs`. The graph instead supplies the
separately cached generator output via `SIX_GENERATED_MESSAGE`; the compiler
consumes those bytes as-is. Both default workflows print
`HELLO FROM A DECLARED SOURCE INPUT`.

Editing `demo/unrelated.txt` leaves both action keys unchanged. Changing the
template's generated bytes rebuilds generator and compiler; changing only its
letter case can rebuild the uppercase generator while leaving the compiler
cached. Changing a compiler-only source leaves the generator cached. This
spike treats inputs as files capped at 1 MiB, not general filesystem trees.
Collected outputs must be regular files with no symlinks in their output paths,
so collection cannot follow a sandbox-created link into the host filesystem.

The action is isolated from the host filesystem, but that does not promise
bit-for-bit reproducible output: kernel behavior, CPU, clock, randomness, and
non-deterministic tools still matter. The unpacked local toolchain cache is
trusted; checked archive digests do not mean the assembled tree is re-audited
on every run. Host tools run the trusted installer scripts during provisioning;
only the build action is filesystem- and network-isolated. There is no dependency
resolution, scoped package lockfile, cross-compilation, real docs/test execution,
remote execution, OS activation, or CI emitter. Everything is Linux x86-64 only.

The persistent executor is a spike, not a build server. It serves one request
at a time, so a client that connects and stalls blocks others; there is no
request timeout, authentication beyond the socket file's permissions, file
watching, or automatic start. It re-reads and hashes every declared input on
each build rather than trusting timestamps, so its reuse across edits comes
from the on-disk action store, which an in-process build shares; it keeps only
the analyzed plan and counters in memory. Running an in-process build and the
executor on one workspace at the same time is unsupported, because the store
is not safe for concurrent writers. The executor does not reload its own
binary: after `run.sh` rebuilds `six-exec`, restart it. Roc compiles the app
into the linked executable; we do not embed its compiler. Memory-mapping the
graph is intentionally deferred: its format is explicitly serializable without
relying on process addresses.
