# Six rewrite plan

This is the plan lishaduck settled on 2026-12-28, copied unchanged from revision 16 of the Amp artifact "Six rewrite plan (combined)". Its numbers come from experiments on Six 0.1.1 and 0.1.2 before the rewrite began. [HANDOFF.md](../HANDOFF.md) says how far the rewrite has come and where results differ from this plan.

---

**Rewrite Six as a Roc program on a small Zig platform, run each plan as one live process, and cache every graph it chooses.** Zig handles whatever could corrupt the store or escape the sandbox, and Roc decides everything else, including what runs next. Six 0.1.2 is out, so the rewrite starts from an empty main branch. GPT-6.3 Astra writes it and Claude Fable 5.2 reviews each step. Every decision at the end is settled.

Your direction depends on Roc scheduling parallel work without slowing it, and in my tests it can. The bigger find is that Six restarts the plan for every choice a library makes. On Loom that is 267 restarts and 16% of a cold build's step time, downloads aside. Experiments ran on a 4-CPU x86-64 orb with Six 0.1.1, Roc 0.1.0 and Loom at `7807911`.

## Roc can schedule, and one live plan beats 267 restarts

| Experiment | Zig, or Six today | Roc, or the change |
| --- | --- | --- |
| Schedule Loom's 1,679 tasks in 4 slots, with sleeps at 1/20 of real time as the tools | 12.57–12.58 s, 31–36 ms of scheduler CPU | 12.58–12.59 s, 57–60 ms |
| Schedule 100,000 empty tasks in 64 slots | 0.91–0.98 s | 0.96–1.00 s |
| Make Loom's 267 choices from recorded inputs, no sandbox | 121.6 s, one process each | **1.96 s in one process, all 267 graphs byte-identical** (one run) |
| Rename a CI job in Loom's plan, all else cached | 35 s, all 267 choices rerun | About 3 s, 4 choices rerun (estimate) |

The driver must ship optimized: in Roc's fast-compile mode, 20,000 tasks took 22 s instead of 0.19 s. I did not test a Roc scheduler with real compilers, cancellation or the live terminal view.

## Zig guards the store and Roc makes the decisions

| Part | Owns | Tested by |
| --- | --- | --- |
| Zig platform | Downloads, unpacking, action keys, store, cleanup, sandbox, cache server, signatures | Zig unit tests: fixed key examples, hostile archives, a kill at each store write |
| Roc driver, which is `six` | Graph checks, scheduling, saved plans, `six.lock`, commands, reports | Roc `expect`s on pure functions, with a simulated clock for the scheduler |
| Plan process, sandboxed | `plan.roc` and the libraries it imports | `expect`s on recorded tool output, such as Cargo's unit graphs |
| Libraries: Cargo, pnpm, Zig, Pub, Elm, Node, Oils | Everything about an ecosystem | The same, plus one small real project each |

Zig computes each key from the action it actually runs, so a scheduling bug can stall or fail a build but cannot store a result under the wrong key. Zig should shrink from 9,326 lines to about 4,500 (estimate). Six has no Zig unit tests today. The rewrite has its own command-line tests for every feature it keeps; the 67 in 0.1.2 serve only as a list of behaviours to cover. Bubblewrap stays as the one host tool.

**Caching graphs means most builds pay none of those 2 s.** Six 0.1.1 already caches them: after a one-line edit to Loom's core, 0 of the 267 choices reran. But it keys each graph on the whole compiled plan, so renaming a CI job discards all 267.

The rewrite keys a library's graphs on the library's digest, its arguments and what the choice read. Renaming the job should then rerun only the 4 choices that carry its name, about 30 ms of work (estimate). This has two costs:

- Each library runs as its own program and takes plain data. I passed Loom's Cargo settings through text and all 267 graphs came out the same, but I have not built the separate program. Calls that pass functions, such as `link` in `Cargo.unit_graph`, keep the broad key.
- A new Cargo library version still costs about 2 s, once. Three choices take 1.4 s of that, and full optimization only brings the total down to 1.6 s, so step 6 must profile the new library.

**A saved plan** is a cache entry holding the compiled plan, each choice, the digest of what that choice read, and the graph it gave. If every digest still matches, the plan never starts. Otherwise it starts once, replays the reads that lead to the changed choices, and takes every other graph from the cache. It records one build and is not a static graph. It helps most on fresh CI machines, which could skip installing Roc and Zig. Loom's graphs compress to 1.1 MB.

**An unchanged build took 2.1 s in 0.1.1 because of a bug, and needs no daemon to be fast.** Every choice takes the 5.8 MB compiled plan as an input, so 0.1.1 reads and hashes that one file 267 times: 1.55 of the 1.79 GB it reads. Six 0.1.2 reads it once, which cut a newer Loom commit from 2.4–2.5 s to 0.77–0.79 s. `six serve` repeats all of it, because it keeps only the plan's 12 top-level tasks between builds.

| Unchanged Loom build | One-shot | With `six serve` |
| --- | --- | --- |
| Six 0.1.1 | 2.1–2.2 s | 2.1–2.3 s |
| Trial that hashes each file once | 0.51–0.55 s | 0.52–0.58 s |
| The same, using the CPU's SHA instructions | 0.38–0.43 s | 0.39–0.41 s |

The rest is rebuilding the 1,670-step graph and its keys. The saved plan therefore also records the size, times and hash of every file the build read. Checking all 4,424 paths took 5 ms, so an unchanged build should take under 0.1 s (target, not built). A daemon could then save only process startup and that check.

## Your direction has five costs

1. **A plan header loses branches and ranges.** Every header points at `.out/platform/main.roc` today. Without that folder Roc must resolve the header itself, and its remote form is a URL ending in a content hash. It refused `…/platform/1.0`. So headers hold hash URLs that `six update` rewrites. Packages named inside the plan can still use branches and ranges, which `six.lock` pins.
2. **Toolchains as ordinary outputs get copied and uploaded unless we prevent it.** Copying Loom's 1.1 GB Rust toolchain took 20 s. Compressed it is 305 MB, and Loom's GitHub cache is already at its default 10 GB limit, mostly with Gradle; Six holds 1.9 GB of it.
   - Merge a toolchain's layers once with hard links (0.2 s) and mount the result read-only. An action that writes to its root gets an overlay on top, or a copy where the host lacks overlays.
   - Key a downloaded toolchain by its archive hash and never put it in a project's cache. Otherwise a fully cached job must download it just to compute keys.
   - Toolchain packages live in a `sixpkgs` repository. It publishes only what it builds, plus copies of upstream files that may disappear. Everything else is a pinned upstream URL.
3. **The lockfile depends on the machine that wrote it.** The `dev` example locks only `@pnpm/exe.linux-x64`, so ARM64 finds no hash. `six lock` must resolve every platform in one pass.
   - A package can also find dependencies by running a tool during the build, as the demo package `welcome` does by scanning `main.c`. `six lock` would run that scan and record what it found, with a hash of what it read. `six build` would use the record, and fail if `main.c` has changed since.
   - Cargo's choices stay in the build, because they choose steps and not packages.
   - A scan cannot run programs made for another platform. So a shared package's CI runs its scans on each platform and publishes the combined result, and projects that use it run none of them. Cargo and pnpm lockfiles already cover every platform.
   - That leaves a project's own scans. If one needs another platform, `six lock` names it and CI on that platform fills it in. Only the demo packages scan today.
4. **Dev-only dependencies leak through the plan.** Using a package compiles its project's whole `plan.roc`, and Roc downloads every package a header names, even unused ones. So exports move to a `package.roc` that the project's own plan imports. Only the root project's `six.lock` counts, as with Cargo.
5. **Every library must share one build API version.** Roc refused to mix two versions of `Build`. Six can point them all at one with Roc's `--replace-dep`, which worked offline, but a breaking change to `Build` means updating every library.

## Assumptions I dropped or changed

| Assumption | Finding |
| --- | --- |
| Planning time is Cargo's own (plan A) | In a cold Loom build, Cargo's planning steps took 24 s and Six's choices 132 s, summed over parallel steps. |
| Mount layers, or copy where the host refuses (both plans) | Overlays need bubblewrap 0.11, and Ubuntu 24.04 has 0.9. Hard-link merging avoids the copy there for read-only roots. |
| Key everything by visible content (plan B) | Right for built outputs, wrong for downloads (cost 2). |
| Zig's standard library can replace curl and xz (plan A) | Yes. 1,200 small requests took 6 s, not 12.7 s, but unpacking `rustc` took 9.7 s, not 4.5 s. |
| Rust coverage needs engine work (neither plan covers it) | No. 32 added lines in `Cargo.roc` produced an lcov file from Loom's 629 core tests. |

`Cargo.coverage` shipped in 0.1.2 and covers workspace members only. On Loom at `71db374a` it counts the same 41,107 lines as `cargo llvm-cov`, with 39,288 run against 39,287. Loom's CI does not use it yet.

**The full Guix chain is still unproven on overlay mounts.** My run finished every earlier stage and 55 of the 155 tasks in the last one with no build failure. One source download timed out, so it could not reach GCC 10.5.0.

## Build it in seven steps, riskiest first

1. **Ship 0.1.2, then freeze 0.1.** Done: both of its checks passed, and Loom runs on it. No patches follow, so Loom works around any later 0.1 bug in its own plan or waits for 0.2.
2. **Empty main, then the Zig platform.** Delete all code on main, including its CI and setup scripts. The 0.1.2 tag keeps it for reference, and nothing is copied from it. *Check:* the platform runs stage0 of the Guix chain from a graph that 0.1.2 exports, matches 0.1.2's outputs, and leaves a usable store after a kill at any point.
3. **Roc driver, live plans and saved plans.** The new Cargo library does not exist yet, so a generated plan the size of Loom's stands in: 267 choices and 1,670 steps. *Check:* renaming a job reruns only the choices that carry its name and no tool, and an unchanged build takes under 0.1 s without a daemon.
4. **Toolchains as packages.** They live in `sixpkgs`, which stays empty until this step. Only the Zig and Roc that compile plans stay pinned inside `six`. *Check:* Six builds itself, a second repository compiles with the chain's TinyCC, and all 138 Guix hashes match with and without overlay mounts.
5. **Packages and the lockfile.** *Check:* x86-64 and ARM64 write identical lockfiles, a moved branch changes nothing until `six update`, and a dependency's dev-only package is never resolved, locked or fetched.
6. **Cargo library and cache client.** *Check:* the Loom gate below. On Loom, it runs the same tests as 0.1.2, renaming a CI job runs no tool, and an unchanged build takes under 0.1 s. Locally, two empty stores share one cache server on the same machine: the second build runs nothing, and still succeeds when the server stops or sends damaged results.
7. **Other libraries and experimental Windows, then 0.2.** *Check:* one pnpm and one Pub repository run their CI on it, a Windows check runs in a CI job that does not block releases, and a workflow builds the release twice, compares and signs it.

## Loom stays on 0.1 until the new Six matches it

Loom's required `rust` check pins Six by hash, so work on main cannot break it. Run the trial from Six's own CI against a pinned Loom commit. A second job inside Loom, which both plans propose, would probably overflow its cache and evict useful results.

Switch when ten paired runs on the same CPU model are no slower at the median for a core edit, an empty cache and a fully cached run. Deliberate format, Clippy and test failures must also fail. Rolling back is reverting one commit.

## All eleven decisions are settled

| Decision | Choice | Why |
| --- | --- | --- |
| What a plan header names | A hash URL that `six update` rewrites | Names only Six understands would break `roc check` and editors. |
| Start from the existing code | No, from a clean slate | Your call. The cost is that Loom's real plan first runs on the rewrite in step 6 instead of step 3. |
| Dependency discovery during builds | Only during `six lock` | Otherwise a lockfile cannot be complete. |
| Coverage in 0.1.2 | Yes | It lets Loom restore the Rust coverage it dropped. |
| Merge `guix-bootstrap` | No. Port its plan in step 4 | Step 4 replaces its engine changes. |
| `six serve` | Drop | Once each file is hashed once, a daemon saves almost nothing. |
| `--remote` | Drop for 0.2 | It copies results over SSH and never uses the cache protocol, so it tests nothing that step 6 needs. |
| A `sixpkgs` repository | Yes, unused until step 4 | Until then no package format exists to put in it. Six publishes a repository's results as one ghcr package, so it adds one entry to the organization's list. |
| Hash the compiled plan once in 0.1.2 | Yes | It is the last 0.1 release, and Loom keeps this cost until 0.2 otherwise. A new release reruns every choice anyway, so the fix loses no other cached results. |
| Native Windows actions | Keep, marked experimental, on x86-64 | They have no sandbox, so their results stay keyed apart from Linux ones. Roc 0.1.0 has no ARM64 Windows compiler, so ARM64 machines run Linux Six in WSL2. |
| 0.2 platforms | x86-64 and ARM64 Linux | macOS needs a different sandbox, and none of your repositories needs it. |

The largest remaining risk is Roc 0.1.0 itself. Fully optimizing Loom's plan and libraries took 38 s to compile, and I have not measured a driver of real size. If step 3 misses its check, the scheduler can move to Zig without changing plans or libraries. I ran nothing on ARM64.
