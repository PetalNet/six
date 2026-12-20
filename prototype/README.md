# Six: a self-hosting Linux x86-64 build executor

Six builds itself and a Cargo demo from [one pure Roc plan](plan.roc).
Use a trusted checkout on a local filesystem with Linux user namespaces,
`flock`, and atomic directory rename. The executor and server share a store.

Install Bash, bubblewrap (`bwrap`), curl, GNU tar, xz, zstd, coreutils,
`cmp` and `flock`. No system Zig or Roc is required. The checks also use
Python 3.9+, native Cargo/Rust and a C linker.

In an Amp orb, executable [`.agents/setup`](../.agents/setup) installs these
prerequisites, including native Cargo, and warms the platform and build caches.
It is safe to rerun and requires no secrets or background services.

From the repository root:

```sh
bash prototype/run.sh          # build or reuse the runtime binary
bash prototype/run.sh self     # build six with six
bash prototype/check.sh        # verify bootstrap, CLI contracts and native Cargo
bash prototype/run.sh internal # run just the generator
bash prototype/run.sh docs     # build server prerequisite; print docs task graph
bash prototype/run.sh probe    # expected failure: undeclared private.txt
cargo install --path prototype/demo --root /tmp/six-demo-install --offline
# After building, build again without rebuilding the platform or executor:
(cd prototype && .out/six build runtime)
```

`.out/six build [GROUP]` reconfigures from the current `plan.roc` and builds,
so the same command follows source and `plan.roc` edits. Without a server it
is a one-shot executor for that build. To keep one executor process alive
across builds, start a server from `prototype/`; it stays in the foreground,
so run it in its own terminal or as a supervised service, and later
`six build` calls go through it:

```sh
cd prototype
.out/six serve    # listens on .out/executor.sock
.out/six build    # same command; served by the running executor
.out/six status   # pid, plan generation, request and cache counters
.out/six stop
```

## The seed builds a sandboxed copy of six

[`provision.sh`](provision.sh) verifies each download against a SHA-256 pin
before extraction. [`bootstrap.lock`](bootstrap.lock) supplies [Zig 0.17.1](https://github.com/roc-lang/roc/blob/0.1.0/build.zig.zon#L4),
Roc 0.1.0, its glue generator, and the platform's musl CRT
and libc. [`toolchain.lock`](toolchain.lock) supplies Rust, Cargo, the Rust
standard library, Alpine musl and libgcc. Each lock selects its own read-only
action root at `.out/toolchains/<lockfile-sha256>/root/`.

1. [`run.sh`](run.sh) uses the pinned tools on the host to compile a temporary
   seed executor and host archive. This is the trusted stage zero.
2. The seed runs `build self` with an empty store. Five ordinary sandboxed
   actions generate the ABI glue, compile the host object, archive it, build
   the executor and link the configurer. The installer compares the plans from
   the seed and sandbox-built configurers, then installs the sandbox-built
   executor and host. It records the output hashes in `.out/stage1.sha256`.
3. [`check.sh`](check.sh) tests a clean bootstrap, then runs the installed
   executor against another empty store. All five output hashes must match
   stage one. A warm rebuild must hit all five entries.

Stop the server before reinstalling after Zig, platform or bootstrap toolchain
changes. An interrupted installation or mismatched link file fails closed;
rerun `bash run.sh` to repair it. `plan.roc` edits only require `six build`.
To reinstall after changing the self-build recipe inside that plan, remove
`.out/bootstrap.sha256` and rerun `bash run.sh`.

## The Roc app exports values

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
Roc allocator checks for leaks on every configuration.

## The executor owns the configurer

Following the configurer/maker split from the
[June 30 Zig devlog](https://ziglang.org/devlog/2026/#2026-06-30), every build
goes through the [executor](executor.zig). It verifies the installed link inputs,
runs the pinned `roc build` on `plan.roc`, then runs `.out/six-configure`, passing the number of an inherited pipe
descriptor, much as Zig passes `ZIG_PROGRESS` to children. The configurer
writes the host's Zig-owned copies of the plan to that pipe, copied before the
Roc values are released; the Roc app never encodes anything, and the
configurer's stdout and stderr stay human-facing, forwarded with Roc's
diagnostics from `.out/configure.log`. Configuration runs on the host with the
executor's environment, like running `roc` directly; only actions are sandboxed.
There is no in-process build path: the linked Roc executable cannot run
actions.

The executor validates each configured plan before adopting it: every
dependency resolves, no cycle exists, and every artifact input names a declared
producer's output. A server retains the adopted plan as a numbered generation.
An identical plan keeps its generation; a different one reports added, changed,
removed, and unchanged tasks. A Roc compile error, failing configurer, or
invalid plan fails that build and leaves the previous generation in place.
Sandboxed tool output is captured to `.out/work/<key>.log` and forwarded to the
client. A server logs a failed build, malformed request, or vanished client and
serves the next request; a build whose client disconnects still runs to
completion and fills the cache.

Whichever process executes, a server for its lifetime or a one-shot `six build`
for one build, holds an exclusive lock on `.out/executor.lock`. A second
one-shot build waits for it, and `six serve` refuses to start while it is held.
The kernel releases the lock when its holder dies, so after a crash the next
`six build` can proceed. `six serve` replaces any stale socket.

The server creates the Unix socket with mode 0600 and checks the `SXR2`
protocol version. Each incoming request and each outgoing frame has a two-second
transfer deadline. Groups are limited to 4 KiB and plans to 16 MiB. The server
handles one request at a time. A running compiler or action has no wall-clock
deadline; a stuck tool can still block the queue. The server does not start
automatically, watch files or reload its own binary.

## Actions consume named artifacts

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
runs the declared command. On a miss the executor mounts snapshots of the bytes
it hashed and gives the action fresh output space. It copies named outputs to
`.out/store/.pending`, syncs the files, directories and receipt, then publishes
the whole directory by rename to `.out/store/<input-key>` and syncs the store.
A failed collection publishes nothing. The next publication clears abandoned staging.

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
cached. Changing a compiler-only source leaves the generator cached. Inputs
are regular files totaling at most 64 MiB per action.
Collected outputs must be regular files with no symlinks in their output paths,
so collection cannot follow a sandbox-created link into the host filesystem.

## Trust and limits

The action is isolated from the host filesystem, but that does not promise
bit-for-bit reproducible output: kernel behavior, CPU, clock, randomness, and
non-deterministic tools still matter. Six trusts the checkout, local action store
and unpacked toolchains; checked archive digests do not mean the assembled tree is re-audited
on every run. Host tools run the trusted installer scripts during provisioning;
only the build action is filesystem- and network-isolated. There is no dependency
resolution, scoped package lockfile, cross-compilation, real docs/test execution,
remote execution, OS activation, or CI emitter. Everything is Linux x86-64 only.

Keep `.out` private. The advisory lock covers cooperating executors in one
workspace. Do not share the store across workspaces or use this server as a
multi-user service. The [GitHub Actions workflow](../.github/workflows/ci.yml)
runs `bash prototype/check.sh` on GitHub; an Amp-only remote needs a separate
CI runner to invoke the same command.
