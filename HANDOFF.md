# Handoff: Six 0.2 rewrite

Written 2027-01-01 by the Amp thread that did the work so far (https://ampcode.com/threads/T-01a2bb29-a1fb-770a-84ce-6368edcdd7da). This branch, `rewrite-0.2`, holds the whole rewrite. `main` is untouched at `da72c24` and nothing has been released, merged or opened as a pull request.

The rewrite follows [docs/rewrite-plan.md](docs/rewrite-plan.md): seven steps, each with a check. **Steps 1, 2, 3 and 5 are done. Step 6 is close to done, step 4 lacks one long-running check, and step 7 is not started.**

## Where each step stands

| Step | State | Evidence, and what is missing |
| --- | --- | --- |
| 1. Ship 0.1.2, freeze 0.1 | Done | Released before the rewrite began. |
| 2. Empty main, Zig platform | Done | All 82 stage0 outputs match stock 0.1.2 (`tests/stage0.sh`). The store survives a kill at every mutating system call of an action (`tests/recovery.py`) and during archive extraction. Reviewed twice. |
| 3. Roc driver, live and saved plans | Done | `tests/live.py`: a generated plan with 267 choices and 1,670 steps. Unchanged build 0.006 to 0.008 s. A job rename reruns 4 choices, starts no tool and no worker, 0.1 to 0.6 s with the run traced. Reviewed. |
| 4. Toolchains as packages | **One check open** | Six builds itself, byte for byte the same twice. A second repository compiles with the chain's TinyCC in both root modes, same hash. The comparison of all 138 Guix package hashes has never finished: every attempt was cut off by an orb pause or a usage limit. See "Step 4" below. |
| 5. Packages and the lockfile | Done | `tests/lock.py`, `tests/update.py`. The x86-64 driver and the ARM64 driver under QEMU write identical lockfiles. Reviewed twice. |
| 6. Cargo library and cache client | **Close-out open** | Loom gate passed on 2026-12-29 (numbers below). Fixes from the last two review rounds are committed but not yet rerun against real Cargo or Loom, and not yet reviewed. See "Step 6" below. |
| 7. Other libraries, Windows, 0.2 | Not started | No pnpm, Pub, Zig, Elm, Node or Oils library, no Windows action, no release workflow. |

Commits by step, oldest first: step 2 is `5b693e1` to `22c1797`, step 3 is `1db86f4`, step 4 is `871923d` and `0ad2f3a`, step 5 is `e8b7f64` to `827f536` without `10993b1`, and step 6 is `10993b1` and everything from `a65dc14` on.

## Where the result differs from the plan

lishaduck asked to hear of these rather than have them worked around. He has answered the first two; the rest are still to raise.

- **Loom's coverage count differs by 22 lines.** loom-core counts 42,173 lines with 40,591 run, against 40,569 under 0.1.2. He accepted this: the tests are timing dependent.
- **A job rename on Loom takes 0.4 to 0.7 s, not milliseconds.** It was 12 s until `4d2f8bd`; he rejected that. In one traced run, compiling the plan took 0.06 s, the two choices that carry the job's name 0.3 s in library programs, and the driver 0.3 s after them, in which it makes about 8,000 each of stat, open and read calls. That last part has not been profiled further. No tool and no worker runs.
- **Plans compile unoptimized (`--opt=dev`).** The plan says the driver must ship optimized, and it does (`--opt=speed`). A plan only declares steps, and optimizing Loom's took 2.7 s against 0.11 s. Six does not compile library programs: a plan names one that is a project file or a step's output, and the Loom trial compiles its own with `--opt=speed`. Six's own ARM64 plan gives the same output either way under QEMU.
- **The Rust toolchain is not built by sixpkgs.** It is upstream Rust 1.100.1 for glibc plus Debian 13 packages pinned through snapshot.debian.org. A musl-hosted rustc measured about twice as slow.
- **ARM64 has only run under QEMU user emulation:** the driver's `lock` and `update`, and a plan's output. No `six build` has run on ARM64, emulated or native.
- **Only `build`, `lock`, `update` and `cache` exist.** Groups, `six ci`, the `result` link, `--json` events, JUnit output and cache cleanup from 0.1.2 have no counterpart, and nobody has decided which of them 0.2 keeps. On 2027-01-01 lishaduck said his concern was speed, not these.
- **The Cargo library supports less than Cargo.** Crates come from crates.io or paths in the project only. Build scripts get a C compiler (Zig) but no C++ compiler. A file in a sibling package's directory cannot be read (`include_str!("../../other/file")`).
- **A release is two bundles,** one for the platform that plans name and one for the platform that library programs name (`build.sh bundle`).
- **A misconfigured cache fails the build.** With `SIX_CACHE` set, a missing or bad key, a bad key file or a socket path that is too long fails every step that would use the cache. A cache that is unreachable, slow, stalled or wrong is only a miss.
- **`source` and `digest` are reserved output names.**
- **A scan filled in on another host may not match.** A scan's key includes the bytes of the scanner program. If each host builds its own scanner, the keys differ and the record CI wrote for the other platform is not found. A step 5 reviewer raised this and no decision is recorded.
- **This branch has no CI, no `.agents/setup` and no README.** Step 2 deleted them with the rest. The plan wants Six's own CI to run the Loom trial against a pinned Loom commit; that does not exist.
- **The switch criterion for Loom is unmeasured:** ten paired runs for a core edit, an empty cache and a full cache.

The Zig side is 2,021 lines (`cache.zig` 409, `host.zig` 59, `platform.zig` 858, `session.zig` 695) against the plan's estimate of 4,500.

## Step 6: what is left

The Loom gate ran on Loom `656821b` with 4 CPUs on a busy orb, Six at `4832ea4` and sixpkgs at `68da0f1`:

| Check | Result |
| --- | --- |
| Cold build | 1,002 steps in 418 s |
| Tests | The same 690 loom-core test names as 0.1.2, plus 11 for loom-preview |
| Unchanged build | 0.007 to 0.008 s |
| Job rename | 2 choices, 0 tool runs; 0.4 to 0.7 s since `4d2f8bd` |
| Deliberate format, Clippy and test failures | Each exits 1 |
| Coverage | loom-preview equal to 0.1.2 (720 lines, 462 run); loom-core as above |
| Two empty stores, one cache server | Publish 501 s, reuse 126 s with 0 tool runs |
| Server stopped or sending damaged results | Covered on a small project by `tests/roots.py`, not on Loom |

To close the step:

1. **Rerun the comparisons against real Cargo** with sixpkgs `22c4381`. The probe workspace and its cases are in `handoff/scripts/cargo-probes` (`cases.sh` prints `ok` or `WRONG` per case) and the second reviewer's cases in `handoff/scripts/review-cargo`. They have not run since the fixes below.
2. **Rerun the Loom gate** with Six `66f5a3e` and sixpkgs `22c4381`, including the two-store cache run.
3. **Settle the rest of the Cargo review.** Fixed in `22c4381`: rustflags from two configuration places, Cargo.lock and `.cargo` as inputs of every step, coverage of programs a test starts, build-script lines with blanks or no final line break, unknown `cargo::` keys, `-Wl,` in configured rustflags, report order. Not done:
   - N2: a file in a sibling package's directory is not mounted. Only documented as a limit in `Graph.roc`.
   - N7: `cargo::unused_dependencies = "deny"` is not enforced. The reviewer suggests stopping with a message when a manifest denies it.
   - N9: editing `rustfmt.toml` or `clippy.toml` reruns Cargo's planning, because `tools/skeleton` copies every `*.toml`.
   - N11: `3e67fd8` replaces control bytes below 0x20 and 0x7f in a library's message but lets U+009B through.
   - N12: a dependency's `rustc-cdylib-link-arg` is not applied, and a `dylib` dependency gets no `-C prefer-dynamic`.
   - `CARGO_PRIMARY_PACKAGE` is set for every member.
4. **Close the test gaps the reviewer found.** `handoff/scripts/review-cargo/mut/*.out` lists wrong implementations that `roc test Graph.roc` and `tests/tools.sh` still pass: identity ignoring features or LTO mode, several `lto_modes` and `profile_flags` mistakes, roles of link directives, Clippy skipping programs, and more. `22c4381` closes the ones on trimming, file patterns, configured flags and coverage programs. `record`, `env.jq`, `lcov`, `skeleton` and the two jq files have no test.
5. **Get a review of the three newest commits.** `4d2f8bd`, `66f5a3e` and sixpkgs `22c4381` have had none. One thing to look at in `4d2f8bd`: the driver now finds a stored result itself and skips the worker, which also skips the worker's `lock-KEY` and its cleanup of `pending-KEY`. A store entry appears by one rename, so I believe this is safe, but nobody has tried to break it.
6. **Measure the ten paired runs** against 0.1.2.

The cache review's findings are all addressed in `66f5a3e` and covered by `tests/roots.py`, which now has a result of several 64 KiB pieces and a server that announces a result and then stalls. The reviewer's own probes are in `handoff/scripts/review-cache`; `w2_failures.py` and `c3_unsigned.py` are the ones to rerun.

## Step 4: the 138 hashes

`sixpkgs/plan.roc` builds the live-bootstrap chain (commit `390b0f2`) through GCC 10.5.0. The check compares the package archives it leaves with upstream's `steps/SHA256SUMS.pkgs`, once with overlay roots and once with copied roots (`SIX_COPY_ROOT=1`):

```sh
python3 sixpkgs/verify.py upstream/steps/SHA256SUMS.pkgs OVERLAY_HOME/.cache/six-0.2/*/store/19a9*/usr COPY_HOME/.cache/six-0.2/*/store/19a9*/usr
```

A full run takes many hours on 4 CPUs and no attempt has finished. At the last comparison, 45 packages had been built in both modes and all 45 matched. Later attempts reached 74 and 70 packages before they were cut off. All 280 upstream source archives were downloaded and verified; eight needed a retry after timeouts.

An attempt is running in this thread's orb and had started 62 packages in both modes on 2027-01-01 (`handoff/scripts/guix/gcc-once.sh`). It uses binaries from an older commit kept aside, so newer commits do not disturb it. The orb pauses when the thread is idle, so it only advances while someone is using the thread.

## Layout

| Path | What it is |
| --- | --- |
| `platform.zig` | The worker: one step per process. Action keys, store, sandbox (bubblewrap), downloads, unpacking. Also `resolve`, `refs` and `release` lookups for `six lock`. |
| `cache.zig` | Cache server (`six cache`) and client: Unix socket, Ed25519-signed results. |
| `session.zig`, `host.zig` | The Zig host under the Roc driver: compiles and runs the plan and library programs in sandboxes, starts workers, keeps the saved build record, writes `six.lock`. |
| `driver/` | The Roc driver, which is `six`: `main.roc`, `Scheduler.roc`, `Lock.roc`. |
| `runtime/` | The platform a plan names (`main.roc`, `Build.roc`, `Kernel.roc`) and the one a library program names (`library.roc`). |
| `plan.roc` | Six's own plan: it builds Six with pinned Zig and Roc. |
| `tests/` | Command-line tests in Python, one file per area. |
| `docs/rewrite-plan.md` | The settled plan. |
| `handoff/sixpkgs/` | The sixpkgs repository's working tree. `handoff/sixpkgs.bundle` has its history. |
| `handoff/scripts/` | Scripts from the orb that ran the checks above. They carry the orb's paths and are a record of method, not a test suite. |

`runtime/Build.roc` is the plan API: `fetch!`, `github!`, `source!`, `run!`, `action!`, `task!`, `scan!`, `choose!`, `produced`, `input`, `finish!`.

## Build and test

You need Linux, Zig 0.17.1 and Roc 0.1.0 on `PATH`, bubblewrap (0.12 here; overlay roots need 0.11), Python 3, `strace`, `cc` and `openssl`. `plan.roc` has the download URLs and hashes of Zig and Roc. `tests/stage0.sh` also needs x86-64 with IA32 support and `gh`.

```sh
bash build.sh          # about 75 s: roc tests of the driver, .six/six and .six/worker
bash build.sh bundle   # both Linux hosts and the release bundles; tests/lock.py needs it
zig test platform.zig
python3 tests/roots.py     # inputs, root modes, cache server and client
python3 tests/dynamic.py   # choices that read a step's output
python3 tests/mounts.py
python3 tests/live.py      # about 70 s: the step 3 check
python3 tests/lock.py
python3 tests/update.py
HOME=/some/empty/dir .six/six build   # Six builds itself
```

All of these passed at `66f5a3e` on 2027-01-01. `tests/stage0.sh` was last run in step 3 and not since; it replays stage0 from a 0.1.2 release and runs `tests/stage0.py`, which runs `tests/recovery.py`. The orb's runs set `TMPDIR` to a directory beside the repository; no failure with `/tmp` was recorded.

A build keeps its store under `$HOME/.cache/six-0.2/PROJECT/store`, so a different `HOME` gives an empty store.

## sixpkgs

`PetalNet/sixpkgs` is still empty: nothing was pushed there, because the first branch pushed to an empty repository becomes its default. To get the repository with its seven commits:

```sh
git clone handoff/sixpkgs.bundle sixpkgs
```

It holds the Guix chain (`Guix.roc`, `Sources.roc`, `plan.roc`, `verify.py`) and the Cargo library (`cargo/`). Its tests:

```sh
cd sixpkgs/cargo
roc test Graph.roc    # 15 expects
roc test Text.roc     # 7 expects
sh tests/tools.sh
python3 tools/embed.py   # after editing tools/*: regenerates Tools.roc
```

`sixpkgs/plan.roc` and the `cargo/` headers name a platform release URL under `PetalNet/six/releases/download/0.2.0/` that does not exist yet. Until a release is published, `handoff/scripts/loom/sync.sh` shows the workaround: copy `runtime/` beside the package and point the headers at it.

Once sixpkgs lives in its own repository, delete `handoff/` from this branch.

## How the Loom trial was run

The trial project is a copy of Loom `656821b`'s `Cargo.toml`, `Cargo.lock`, `core/`, `preview/` and `vendor/` with `handoff/scripts/loom/plan.roc` as its `plan.roc`. Then:

- `sync.sh` copies `runtime/` and `sixpkgs/cargo/` into it and compiles the library program (45 s).
- `loom.sh` builds it; `fail.sh` makes the three deliberate failures; `cache.sh` runs two stores against one cache server.
- The rename test replaces `Coverage("test", ` with `Coverage("unit-tests", ` in `plan.roc` and builds again.
- `loom-old.sh` runs stock 0.1.2 on the same commit for the list of test names. It needs a raised open-file limit.

## State that exists only in the orb

The thread's orb keeps a folder, `.amp/in/orb-backup/`, that is not in any repository. Another Amp thread can fetch files from it with `amp.download_thread_file`. Apart from what `handoff/` copies, it holds:

- the running GCC builds, their stores (`gcc-overlay`, `gcc-copy`) and logs (`gcc-logs/`),
- the 280 verified source archives and upstream's checksum lists (`upstream/`),
- the Loom trial project with a warm store (`rs/`), and Loom itself (`loom/`),
- the reviewers' probe workspaces with their logs (`fix9`, `review6` to `review11`),

The experiments behind the plan are in the planning thread's orb (https://ampcode.com/threads/T-01a2ba62-2d22-745c-b7ec-b839defac6f9), under the same folder name.

None of it is needed to continue, but rebuilding the Loom store costs about 7 minutes and the Guix chain many hours.

## Rules lishaduck set for this work

- Start from a clean slate. The `0.1.2` tag is there to look up behaviour or to run for comparison, but no code is copied from it or from the experiments.
- Each step is reviewed by a second model that gets the diff and what the step must do, without being told what to expect. Its findings are settled before the step counts as done.
- When a result contradicts the plan, tell him. Keep updates short.
- Tags, releases and the `guix-bootstrap` branch stay. Loom's required check runs Six 0.1.2 pinned by hash and has to keep working throughout.

## Things learned the hard way

- Roc 0.1.0 reserves `app`, `has`, `packages`, `targets` and `package`, and a module cannot be named `Try`.
- Roc refuses two versions of `Build` in one program. When a plan fails to compile with Roc's "platform dependency mismatch", the driver compiles it again with `--replace-dep` (`session.zig`, `compilePlan`). `tests/update.py` covers it.
- GitHub refs come from one `git-upload-pack` request. The REST API was dropped because of its rate limit.
- `SO_RCVTIMEO` was dropped for cache deadlines in favour of non-blocking sockets and `poll`.
- GitHub event subscriptions failed for these repositories because an organization owns them; CI was polled with `gh`.
- A supervised service starts with a soft limit of 1,024 open files, which Loom's parallel tests exhaust. The worker raises the limit for every sandbox to the same value.
