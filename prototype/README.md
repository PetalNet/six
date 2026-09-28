# Zig + Roc plan spike (throwaway)

Question: does it feel reasonable to write a **pure, inferred Roc plan** and let
**Zig analyze its task graph**? This is a planning spike, not a build system.

Install [Zig 0.16.0](https://ziglang.org/download/) and
[Roc nightly-2026-09-12-220fd47](https://github.com/roc-lang/nightlies/releases/tag/nightly-2026-09-12-220fd47)
on `PATH`. From the repository root:

```sh
bash prototype/run.sh          # runtime packages
bash prototype/run.sh docs     # private doc tool and prerequisites
bash prototype/run.sh test     # test and prerequisites, not doc tool
```

The first run fetches the pinned [Zig-hosted Roc platform
bundle](https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/tag/1.0.0)
into ignored `.platform/`; compiled programs and the intermediate JSON plan
live in ignored `.out/`. Roc defines the records and their dependencies in
[`plan.roc`](plan.roc). Its `plan` and `encode` functions are pure; the sole
effectful `main!` prints JSON. [`engine.zig`](engine.zig) parses that versioned
plan, chooses a named group's roots, topologically orders their transitive
dependencies, and displays each task's build/host/target roles. The docs
tool is absent from the runtime and test selections. The output is a possible
CI dependency order, **not** generated CI configuration.

This does **not** build packages, resolve versions, create lockfiles, sandbox
actions, execute tasks, cross-compile a program, or activate an OS. The
"package closure" is only the selected task labels, not locked dependencies.
The hand-written JSON encoder works only for this example's fixed labels;
a real protocol needs a proper encoder and diagnostic/source location model.
This uses a process/JSON boundary rather than embedding Roc in the Zig
executable; that is the main integration question left open by this spike.

Verdict: the Roc-to-Zig boundary works and group selection is easy to inspect.
It does not yet test whether Roc feels good for reusable package rules or
whether a Zig host can execute the resulting actions hermetically.
