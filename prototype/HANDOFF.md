# Continuation context

Six is a self-hosting Zig executor with a pure Roc build plan for trusted
Linux x86-64 workspaces. Work lives on **`prototype/zig-roc-plan`** in
<https://ampcode.com/@lishaduck/six>. Fetch and check out that branch in a fresh
orb; it has not been merged into the default branch.

Source conversation: <https://ampcode.com/threads/T-01a0e976-68b9-72cc-8b66-d69c8117e847>.

## Read first

- [README](README.md): current architecture, run commands, cache/sandbox
  contracts, and explicit limitations.
- [Prior-art research](../research/build-system-prior-art.md): dated primary-source
  comparison. Its conservative unknowns describe the sources reviewed then,
  not a reopening of the user's settled choice of strict Roc evaluation.
- [Setup](../.agents/setup): idempotent orb bootstrap. The pinned tools live at
  `prototype/.out/zig` and `prototype/.out/roc`. Generated glue, linked
  platform archives, executables and caches are ignored.
- [Checks](check.sh): `bash prototype/check.sh` runs the maintained CLI tests
  in disposable workspaces, including the two-stage byte comparison. Use this
  instead of the historical scratch commands below. Stop `six serve` before
  changing the executor or reinstalling link inputs.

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
claim), `.out/six` is the executor and entry point. Each `six build` compiles
`plan.roc` into `.out/six-configure`, runs it, and reads the plan that it
writes to `.out/plan.json`; there is no in-process build path. `six serve` keeps one
executor alive across builds and retains the last accepted plan; without a
server, `six build` is a one-shot executor. An exclusive `.out/executor.lock`
serializes executors on the store. The README describes the protocol, recovery
behavior, and limitations. The configurer keeps the initialized
`std.Io.Threaded` and copy-before-release ownership; the executor owns its own
initialized `std.Io.Threaded`, which must receive the process environment or
spawned `roc` loses `HOME`, and checks its allocator for leaks on exit.

Alpine dropped the pinned `musl-1.2.5-r3.apk` from v3.20 and its mirrors, so
`toolchain.lock` pins `musl-1.2.5-r4.apk`; its SHA-256 matches the
signature-verified archive (see below). The lockfile digest is part of every action key, so toolchains and
action caches built from the r3 lock do not carry over.

Verified in an orb on 2026-12-20 (sudo available, 4 vCPUs with AVX2):

- `bash .agents/setup` passed from empty tool and action caches.
- `roc check`, `roc fmt --check`, `zig fmt --check`, `bash -n`, and
  `git diff --check` passed; `run.sh docs`, the `probe` isolation failure,
  unknown-group failure, and native offline `cargo install` behaved as before.
  The refactor left both default action keys unchanged.
- A scratch end-to-end script (kept outside the repository; not a committed
  suite) ran 56 checks in a copied workspace, mostly against one server PID:
  cold builds and demo output; identical plans keeping their generation;
  unrelated, content, case-only, and compiler-only source edits with the
  expected per-action hits and rebuilds; a `plan.roc` env change picked up by
  plain `six build` as generation 2 (2 changed, 4 unchanged) that rebuilt only
  the compiler, and its revert reusing the original compiler entry; a plan
  omitting the generator rejected with `UnknownDependency` and a Roc type
  error rejected with its diagnostic forwarded, each keeping generation 3; the
  `private.txt` probe failing inside the sandbox with the server still
  serving; a malformed request dropped; a killed client's build completing
  into the cache; `SIGKILL` of the server mid-build taking its sandbox with
  it, then a one-shot build over the stale socket, a second concurrent
  one-shot build waiting on the lock and reusing the first one's results, a
  restarted server reusing the disk cache, and a leak-free `stop`.
- `run.sh` rebuilt `.out/six` while a server was running and built through it.
- `musl-1.2.5-r4.apk` verified against Alpine's
  `alpine-devel@lists.alpinelinux.org-6165ee59.rsa.pub` (identical copies from
  alpinelinux.org/keys and the aports GitHub mirror): the signature over the
  control segment verifies, its `datahash` matches the data segment, the signed
  v3.20 `APKINDEX` lists the same control checksum, and the whole file matches
  the lock's SHA-256.

## Bootstrap and recovery contracts

The `self` group in `plan.roc` uses ordinary actions and a dedicated
`bootstrap.lock` so compiler pin changes do not invalidate Cargo inputs.
Keep the host object and archive as separate actions: Zig's `build-lib`
embeds a random temporary path in the archive. Stage zero uses that command
only to seed the build; the installed archive comes from `zig ar rcsD`.

The workspace lock protects link installation and action publication. The
executor checks `.out/link.sha256` before compiling the plan, snapshots the
bytes hashed for each action, and renames complete output sets into the store.
The socket is owner-only. The two-second deadlines cover incoming requests
and outgoing frames, not compiler or action execution. The README describes
the trust boundary and repair commands.

## Suggested skills

- `prototype` for continued exploratory implementation.
- `codebase-design` for deciding the persistent executor/configuration boundary.
- `orb-setup` if changing bootstrap or diagnosing fresh-orb setup.
- `diagnosing-bugs` for failures; `tdd` if the next task requests test-first work.
