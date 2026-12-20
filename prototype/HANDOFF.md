# Continuation context

This is a for-fun, throwaway Zig-engine/Roc-DSL prototype of a Nix alternative,
not a production build system. Work lives on **`prototype/zig-roc-plan`** in
<https://ampcode.com/@lishaduck/six>. Fetch and check out that branch in a fresh
orb; it has not been merged into the default branch.

Source conversation: <https://ampcode.com/threads/T-01a0e976-68b9-72cc-8b66-d69c8117e847>.

## Read first

- [README](README.md): current architecture, run commands, cache/sandbox
  contracts, and explicit limitations.
- [Prior-art research](../research/build-system-prior-art.md): dated primary-source
  comparison. Its conservative unknowns describe the sources reviewed then,
  not a reopening of the user's settled choice of strict Roc evaluation.
- [Setup](../.agents/setup): executable, idempotent orb bootstrap. It installs
  Zig 0.16.0 and Roc nightly-2026-09-12-220fd47 plus prerequisites, then builds
  and warms the prototype. Generated glue, linked platform archives, and caches
  are ignored and must be regenerated in each fresh environment.

## Settled intent

- Zig and Roc are intentional choices for fun. The user accepts their maturity
  risks. Roc's strict, pure, statically typed, inferred model fits; annotations
  are welcome, but Java-style annotation ceremony is not.
- The eventual scope includes fine-grained monorepo actions, build servers and
  personal operating systems, native ecosystem ergonomics, private dependency
  groups with scoped locks, explicit build/host/target roles, static binaries
  and dynamic systems, and CI as a projection of tasks and dependency edges.
  These are goals, **not claims about this spike's implemented features**.
- Packages must be hermetic. Applications should have a gradual path to
  hermeticity without replacing commands such as `cargo install`.
- Isolate actions from the world; do not snapshot or hash ambient host `/usr`
  or global machine state. Docker/OCI was a bootstrap experiment and is no
  longer used. The current toolchain is assembled from checksum-pinned native
  archives; bubblewrap supplies filesystem/network isolation.
- Data-oriented storage is desirable. Dense dependency IDs and pointer-free
  graph snapshots are implemented; memory-mapping allocator/process memory
  is not the goal, and persistent storage must not depend on raw pointers.
- Application configuration should be clean pure values, not a program that
  encodes a plan onto stdout. The custom platform now supplies the actual
  structured Roc-to-Zig hosted interface.

## Adapter boundary

The user explicitly confirmed that bundling Cargo with the platform is fine
**as packaging convenience**, not as a privileged platform facility.
`platform/Cargo.roc` is a pure library importing `Build` and returning ordinary
actions. Neither the host ABI nor Zig executor knows Cargo. Future extraction
into a package must share the Build API, not introduce special executor cases.
The current fixed Rust/toolchain paths are prototype adapter policy.

## Verification at handoff (2026-09-30)

- `roc check prototype/plan.roc`: no errors.
- `roc fmt --check prototype/plan.roc prototype/platform/*.roc`,
  `zig fmt --check prototype/host.zig prototype/engine.zig`,
  `bash -n .agents/setup prototype/run.sh`, and `git diff --check`: passed.
- `bash .agents/setup` passed twice after the refactor (about 15–16 seconds
  with warm toolchain caches).
- Fresh platform bootstrap downloaded and checked the CRT/libc bundle and glue
  source, linked `.out/six`, and built both actions from a cold action cache.
  This check reused the existing pinned toolchain archive cache.
- Manual temporary fixtures verified cold/warm builds and expected binary
  text; content-preserving generator changes rebuilt only the producer;
  changed artifact bytes rebuilt both actions; unrelated file edits hit both
  caches. Both original action keys survived the refactor.
- Probe isolation and unknown-group failures returned status 1 without Roc
  allocator leaks. Docs/test group traversal passed, but those aggregate tasks
  remain graph-only placeholders.
- A temporary Roc app exercised 22/23/24-byte strings, quoted/newline/Unicode
  artifact names, and shared values without allocator leaks. A numeric Cargo
  `root` was rejected by Roc as a type error.
- Those temporary fixtures were removed; these are executed manual checks,
  **not a committed automated regression suite**. For repeatable cold checks,
  copy demo/generator/lockfile to a temporary working directory, share only
  `.out/toolchains`, and run the linked `.out/six` with that directory as cwd.

A cold-build check caught the host initially using Zig's allocation-free global
I/O instance: process spawning failed with `OutOfMemory`. `host.zig` now owns an
initialized `std.Io.Threaded` instance. Do not replace it with the global
instance just because warm cache-hit tests pass. Roc values must also be copied
before release: inline strings cannot safely supply retained borrowed slices,
and generated recursive teardown handles nested/shared ownership.

## Persistent executor spike (2026-12-20)

Following the [June 30 Zig devlog](https://ziglang.org/devlog/2026/#2026-06-30)'s
configurer/maker split (borrowed for process separation, not as a hermeticity
claim), `.out/six-exec serve` is a separate process that retains the last
accepted plan and accepts replacement plans from the linked Roc configurer over
`.out/executor.sock`. The README describes the protocol, recovery behavior, and
limitations. Unlike Zig's maker, the executor does not spawn or rebuild the
configurer; the user reruns `roc build` after `plan.roc` edits. The host keeps
its initialized `std.Io.Threaded` and copy-before-release ownership; the
executor owns its own initialized `std.Io.Threaded` and checks its allocator
for leaks on `stop`.

Alpine dropped the pinned `musl-1.2.5-r3.apk` from v3.20 and its mirrors, so
`toolchain.lock` pins `musl-1.2.5-r4.apk` by a digest recorded on first
download. The lockfile digest is part of every action key, so toolchains and
action caches built from the r3 lock do not carry over.

Verified in an orb on 2026-12-20 (sudo available, 4 vCPUs with AVX2):

- `bash .agents/setup` passed from empty tool and action caches.
- `roc check`, `roc fmt --check`, `zig fmt --check`, `bash -n`, and
  `git diff --check` passed; `run.sh docs`, the `probe` isolation failure,
  unknown-group failure, and native offline `cargo install` behaved as before.
  The refactor left both default action keys unchanged.
- A scratch end-to-end script (kept outside the repository; not a committed
  suite) ran 50 checks against one executor PID in a copied workspace: cold
  builds and demo output through the executor; identical resubmission keeping
  its generation; `six-exec build` after unrelated, content, case-only, and
  compiler-only edits with the expected per-action hits and rebuilds; a
  `plan.roc` env change accepted as generation 2 (2 changed, 4 unchanged) that
  rebuilt only the compiler, and its revert reusing the original compiler
  entry; a plan omitting the generator rejected with `UnknownDependency` while
  generation 3 kept building; the `private.txt` probe failing inside the
  sandbox with the executor still serving; a malformed request dropped; a
  killed client's build completing into the cache; `SIGKILL` of the executor
  mid-build taking its sandbox with it, followed by in-process fallback over
  the stale socket, a restart that removed it, disk-cache hits, and a
  leak-free `stop`.
- `run.sh` rebuilt `six-exec` while an executor was running and submitted
  through it.

Possible next steps, none authorized yet: let the executor own and re-run the
configurer, bound or time out stalled requests, and make the store safe for
concurrent writers.

## Suggested skills

- `prototype` for continued exploratory implementation.
- `codebase-design` for deciding the persistent executor/configuration boundary.
- `orb-setup` if changing bootstrap or diagnosing fresh-orb setup.
- `diagnosing-bugs` for failures; `tdd` if the next task requests test-first work.
