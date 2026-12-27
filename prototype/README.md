# Six: a build executor and package manager

Six builds itself and a Cargo demo from [one pure Roc plan](plan.roc).
The same plan builds [local packages](Packages.roc) that discover dependencies at build time.
Use it on a local filesystem with Linux user namespaces, `flock`, and atomic
directory rename. All your repositories share [one store](#all-repositories-share-one-store).

**On Linux and in WSL2, a repository's plan and tools run only in a sandbox.** Windows
itself has none, so there a plan can read any file that you can and send it to a server.
Build only repositories that you trust there. [What Six trusts](#trust-and-limits) has
the details.

Install Bash, bubblewrap (`bwrap`), curl, GNU tar, xz, zstd, coreutils,
`cmp` and `flock`. No system Zig or Roc is required. The checks also use
Python 3.9+, OpenSSL, an OpenSSH server, native Cargo/Rust and a C linker.

In an Amp orb, executable [`.agents/setup`](../.agents/setup) installs these
prerequisites, including native Cargo, and warms the platform and build caches.
It is safe to rerun and requires no secrets or background services.

From the repository root on Linux x86-64:

```sh
bash prototype/run.sh          # build or reuse the runtime binary
bash prototype/run.sh self     # build six with six
bash prototype/check.sh        # verify bootstrap, CLI contracts and native Cargo
bash prototype/run.sh internal # run just the generator
bash prototype/run.sh test     # run the demo and verify its output
bash prototype/run.sh docs     # generate a Markdown usage example from the demo
bash prototype/run.sh crates   # compile a Cargo workspace, one cached action per crate
bash prototype/run.sh packages # choose and build Six packages with the Roc library
bash prototype/run.sh interop  # link Zig into a Rust program, and Rust into a Zig program
bash prototype/run.sh probe    # expected failure: undeclared private.txt
cargo install --path prototype/demo --root /tmp/six-demo-install --offline
# After building, build again without rebuilding the platform or executor:
(cd prototype && .out/six build runtime)
```

In a terminal, a build shows the steps that are running, each with its time and the last
line that it printed, then what comes next and how much is left. A `+` after what is
left means that the plan can still add steps. The build ends with a summary that names
what failed. Windows, a terminal with `NO_COLOR` set and anything that is not a
terminal get plain text instead.

As plain text, a build prints each action that it runs and how long that took, then what it built.
If it built one thing, it also prints where the outputs are:

```text
$ six build
✓ app:server
    result/six-demo
0 run, 2 cached, 0.1 s
```

As in Nix, `result` is a link beside `plan.roc` that leads into the store. It is always a
directory, which holds each output of the group by name. If two outputs have the same
name but not the same contents, Six leaves both out and prints where they are in the
store. A build that fails or has no outputs leaves `result` alone, and so do `six ci` and
`six build --no-link`. If there is a `result` that Six did not make, Six keeps it, says
so and prints the paths in the store. On Windows, `result` is a directory junction, and
only a group with one output gets it.

If an action fails, its log follows, and Six still finishes everything that does not
need its result. The build ends with what failed and what never ran:

```text
failed app:server: BuildFailed
skipped app:test: needs app:server
six: BuildFailed
```

`six build GROUP --fail-fast` starts nothing more after the first failure instead, and
only waits for what is already running. `six build GROUP -v` prints everything
instead: Roc's messages, the build order, cache hits and the log of each action.
`six` on its own lists the groups that you can build.

`six build GROUP --json` prints [events](#builds-send-events) for other programs, and
[CI gets](#ci-shows-what-each-check-came-to) folded logs, a job summary and JUnit XML.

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

### Build on another machine

`--remote HOST` runs the whole build on another Linux machine and brings back what the
group ends in, which `result` then holds as after a build here:

```text
$ six build --remote builder@fast.example
✓ app:server
    result/six-demo
0 run, 2 cached, 0.1 s
```

HOST is anything that your `ssh` accepts, such as an alias from `~/.ssh/config`. That
machine needs a CPU like this one's, Bash, bubblewrap, curl, `flock`, GNU tar, xz and
zstd, but not Six. The build there always runs a copy of the `six` that you started,
which Six sends if that copy is missing, so versions never differ.

In a Git repository, Six sends the files that Git tracks or would add. Files that
`.gitignore` names stay here, so a plan that reads one fails there. Without Git, Six
sends everything but `.out` and the `result` links. Downloads use the logins of the remote
machine, whose `SIX_JOBS` and `SIX_DOWNLOADS` also apply.

The answers to [offers of prebuilt results](#download-prebuilt-results-instead) are the
remote machine's own too. Yours are never sent, and answering here does not change
them. A remote build never waits for an answer. It fails, and prints the command that
answers on that machine.

The remote machine keeps the workspace in `~/.cache/six/remote`, and its results in the
store there, so the next build on it reuses them. If you stop Six or lose the connection,
the remote build stops too. The exit status is the build's, or 255 if `ssh` fails.

Six copies the group's outputs to the store here and hashes them itself. A build here
still runs its own actions, unless you trust the machine:

```sh
six trust ssh:builder@fast.example     # `six decline` takes it back
```

Write HOST as you give it to `--remote`. From then on, each build on that machine also
brings back the outputs of every action that the store here lacks, and records them. All
your repositories then reuse them as if the actions had run here. So trust a machine only
if you trust everyone who can change files in that account.

`six decline` keeps what is recorded already. A result that you have already stays. Six
records nothing that [publishers](#download-prebuilt-results-instead) made, and nothing
from a machine where it cannot set the host name that actions see, as in Docker by
default. An action whose source directory holds ignored files still runs here, as those
were not sent.

If the group ends in a download, that stays on the remote machine, and Six prints it as
`HOST:PATH`.

With `--json`, a remote build prints the same [events](#builds-send-events) as one here,
and what SSH says goes to standard error. `done` comes once the results are here. Only the
outputs of tasks in its `results` are. Unless you trust the machine, those of other tasks
stay there, although their events have paths in the store here too. If the connection
drops during the build, `done` has an `error`. If the build never starts there, such as
when SSH cannot connect, there are no events.

`--remote` works while `six serve` is running and does not use it. It does not work on
Windows.

## Adopt Six in a repository

Install the executor, a single static binary, onto `PATH`:

```sh
bash prototype/run.sh install          # copies .out/six to ~/.local/bin/six
bash prototype/run.sh install /usr/local/bin
```

Then write a `plan.roc` at the root of the repository, add `.out/` and
`result` to `.gitignore`, and run `six build`. [Any repository can have a
plan](#any-repository-can-have-a-plan) covers what a plan names.

A fresh clone needs only the installed `six`. The first build that needs a
toolchain lock assembles it from its pinned, checksummed archives in
`${XDG_CACHE_HOME:-~/.cache}/six`. Later clones reuse that tree and every result there,
since identical sources produce the same action keys in every clone.

Run Six from the directory that holds `plan.roc` or any directory below it. Six
walks up to the nearest one, stopping at a Git or `.out` boundary.

### A plan has outputs and workflows

`outputs` lists what the repository builds, and `workflows` what CI checks:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Ci
import pf.Plan

plan : Plan
plan = {
	outputs: [site],
	workflows: [
		Ci.workflow("ci", {
			on: [Push("main"), PullRequest],
			jobs: [Ci.job("lint", [lint]), Ci.job("test", [unit, browser])],
		}),
		Ci.workflow("nightly", { on: [Schedule("0 6 * * *")], jobs: [Ci.job("links", [links])] }),
	],
}
```

- `six build` builds the outputs in the group `runtime`, or all of them if there is no
  such group, and `six build GROUP` those in another. It runs no workflow.
- `six build ci` runs every job of that workflow.
- `six build ci/test` runs one job. Another workflow can have a `test` of its own.

A CI server passes on what happened, and Six runs the workflows whose `on` lists it:

```sh
six ci push main
six ci pull_request
six ci schedule "0 6 * * *"
```

If no workflow does, Six says so and the command succeeds. Branch names and cron
expressions must match exactly. `on` chooses only what runs. A pull request can
change its own plan, so the server must decide from the event itself, and never from
the plan, whether to trust a run with secrets.

`six` alone lists every group, workflow and job. A build in several jobs runs once.
Six refuses two workflows with one name, two such jobs in a workflow, and a workflow
named after a group in `outputs`.

[`Plan`](platform/Plan.roc) gives each field a default, which works only with the
line `plan : Plan`. Without it, Roc asks for the fields that the plan leaves out.

### Adopt a pnpm project

In a repository whose `package.json` pins pnpm 9, 10, 11 or 12 in
`packageManager`, add this `plan.roc`. It installs with that pnpm, builds each
package, then runs the root's `test` script:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Node
import pf.Plan
import pf.Pnpm

build = Pnpm.script("build", { writes: ["dist"] })

test = Pnpm.script("test", { needs: [build], reads: ["tsconfig.json"] })

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node: Node.file(".nvmrc", Musl),
		root: [test],
		each_package: [build],
	}),
}
```

Each script is an action with its own sandbox and cache entry. It sees the packages
it can use, the files in `reads`, and what the scripts in `needs` wrote. A script in
`each_package` runs after all of those in the packages that its own package uses.
`writes` lists the paths to keep, relative to where the script runs, so a script
that needs another only sees what that one declares.

`six build test` runs one script and what it needs, and `six build` runs them all.

A script can also take `inputs` that other builds made, and `modules: Copied` gives it a
private copy of `node_modules` to write in. `Pnpm.command` names any other pnpm command,
such as a script with arguments:

```roc
no_attw = Pnpm.command("no-attw", ["run", "build", "--no-attw"], { writes: ["dist"] })
```

`only: ["apps/slide"]` runs the scripts in `each_package` just for those packages and
the ones they use, and `six build slide` builds that one.
`source: Fetched(archive)` builds a workspace from another repository, where `archive` is
a `Build.fetch` that unpacks it. The plan and `six.lock` stay in this one.
[`Pnpm.workspace`](platform/Pnpm.roc) has a few more settings with defaults.
`Pnpm.install` is the lower level, for a plan that joins pnpm to other builds itself.

Set `config: []` if the repository has no `pnpm-workspace.yaml`, and add
`.out/` to `.gitignore`. Then `six build` runs it. [How pnpm plans
work](#a-plan-can-install-and-build-a-pnpm-workspace) covers what each action
sees.

[examples/repositories](examples/repositories) holds complete plans for ten
repositories: a 32-project monorepo of web apps, a 20-member workspace, a
single package, a Nuxt site's command-line tool and the specs that use its
packages from JSR, an Elm site whose packages run install scripts, a Dart
command-line tool, packages for Flutter, a Rust crate with 450 dependencies, an
Astro site, and the container images that serve it.

`Node.file` reads the release from `.nvmrc`, `.node-version`, or the
`pnpm-lock.yaml` of a project that pins Node in `devEngines.runtime`. Without such
a file, name one, as in `Node.release("25.2.1", Musl)`. A shorter version, such as
`25`, means the newest 25 release that your copy of Six knows. Six carries the
checksums of the Linux releases since Node 18, so nothing is trusted on download. To
use a later release, update Six, or give the plan [a lock of your
own](#any-repository-can-have-a-plan) with `node: Build.ready("node.lock")`.

`Musl` or `Glibc` picks the C library, and pnpm installs the native packages for
it. Some packages, such as `@duckdb/node-api` 1.x, only have builds for glibc.
Node has musl builds for ARM64 from 22.21.1, 24.9.0 and 25.2.0 on.

## Run Windows tools natively

A toolchain lock whose first line is `# host windows-x86_64` pins one zip archive
of Windows tools:

```text
# host windows-x86_64
b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e https://ziglang.org/download/0.17.1/zig-x86_64-windows-0.17.1.zip
```

`six.exe` downloads it with Windows curl, taking Zig from its
[community mirrors](https://ziglang.org/download/community-mirrors/) first, checks the hash and unpacks it into
`%LOCALAPPDATA%\six\.out\toolchains\DIGEST\root` without its top-level directory. Its actions run
on Windows itself, with no WSL2, and build for that host. Paths in a plan keep
their Linux spelling: `/tmp/work` names the action's input copies, `/tmp/out`
its output directory, `/tmp` a private temporary directory, and any other
absolute path the toolchain root, so `/zig` runs `root\zig.exe`. `PATH`
entries map the same way.

Windows has no mount namespaces, so native actions are contained, not
sandboxed. Each runs in a fresh directory of private copies of its declared
inputs, with a clean environment whose profile and temporary directories are
private, inside a job object that kills everything it starts when the action
ends. Nothing stops it from reading other files or using the network. Its
action key records that weaker isolation, so its results never stand in for
a bubblewrap action's. Linux refuses these locks with
`ToolchainNeedsWindowsHost`.

On Windows, a task naming `bootstrap.lock` uses Six's
[native Zig lock](windows-x86_64.lock). Set `SIX_WINDOWS_ACTIONS=wsl` to run
plans in bubblewrap under WSL2 instead, for full isolation and the same action
keys as Linux; `native` is the default.

### Roc plans run on Windows too

`six build` and `six lock` read a repository's `plan.roc` on Windows, with the
[platform that Six writes](#any-repository-can-have-a-plan) to `.out/platform`. The
whole plan runs in one place:

- Natively, by default. Windows' own Roc compiles the plan, its choices run as native
  actions, and `bootstrap.lock` means Six's native Zig lock, or the workspace's
  `windows-x86_64.lock`. A task whose lock pins Linux tools, such as `toolchain.lock`
  or `node.lock`, fails with `ToolchainNeedsLinuxHost`. Roc has no compiler for ARM64
  Windows, where every plan needs WSL2. `Cargo.roc` and `Zig.roc` need x86-64 there,
  as on Linux.
- In WSL2, with `SIX_WINDOWS_ACTIONS=wsl`. Linux Roc compiles the plan there, and
  each action runs in bubblewrap with the key it has on Linux, apart from the choices.

A task runs a program among its inputs by its full name, such as
`/tmp/work/tool.exe`. A native build is [for Windows](#a-build-is-for-this-machine-or-another)
unless `--target` says otherwise, and one in WSL2 is for Linux. This checkout's own plan
builds only on Linux.

`Pnpm.roc` works in WSL2. A `node_modules` needs Linux links and execute bits, so the
store on Windows keeps one as a tar archive, whose digest is the one that the
directory has on Linux. The first action that uses it unpacks it into `six/trees` in
the WSL user's cache, where later actions mount it. Six unpacks it again if you delete
that directory. A native action that keeps a directory's links fails with
`TreeOutputUnsupported`.

## Build on Windows with WSL2

With `SIX_WINDOWS_ACTIONS=wsl`, `six.exe` keeps the store in `%LOCALAPPDATA%\six`
and downloads with Windows' own curl. On a cache miss it runs the action inside
bubblewrap in the default WSL2 distribution, with no unsandboxed fallback. The
server requires Linux.

A Windows drive records no execute bits, and WSL may report its files as
0644, so Six marks files executable inside the sandbox itself: entries a
tarball packs with the execute bit, and copied files git tracks as executable,
such as `./scripts/typegen.ts`. Six reads those modes from `.git/index`
directly, so it needs no Git installation, and the same commit keys the same
actions as on Linux. Outside a Git checkout, or for untracked files, a file is
executable when it starts with `#!` or is a linked Linux program. Six
passes bwrap's options through a file, since a large graph's mounts exceed
Windows' 32,767-character command line, and removes each action's input
copies from inside WSL, so Windows never handles the Linux symlinks bwrap
leaves there. Links reach the sandbox as one directory rather than one bwrap
option each, since bwrap accepts at most 9000 arguments; on Windows, WSL unpacks
them from a tar into its own `/tmp`.

Use a local drive accessible to WSL2. In the default distribution, install
the Linux prerequisites above and enable unprivileged user namespaces for
`/usr/bin/bwrap`. `six.exe` assembles missing toolchains in the WSL user's
cache, as on Linux. To build `.out/six.exe`, run `bash windows.sh` from `prototype/`
on that drive, or on Linux. It builds for this machine's CPU; name `x86_64` or
`aarch64` for another. ARM64 Windows needs ARM64 WSL2.

From PowerShell in `prototype/`, run:

```powershell
.\check-windows.cmd      # x86-64 only
.\check-windows.cmd wsl
```

The check builds a [Roc plan](examples/windows/plan.roc) in a temporary
workspace, checks the cache hits and runs the program. With `wsl` it does so in
WSL2, followed by a [pnpm plan](examples/windows/pnpm.roc), and without it,
natively. Keep the WSL toolchains in place and use one host per workspace: Windows and
Linux do not see each other's lock on `.out`, and each has a store of its own.

## The seed builds a sandboxed copy of six

[`provision.sh`](provision.sh) verifies each download against a SHA-256 pin
before extraction, and unpacks it in a sandbox. It downloads, decompresses and writes
out a lock's archives side by side, and adds them to the toolchain in the lock's order.
Nothing from an archive runs: Rust's files go where its installer would put them. It gets Zig from
up to four random [community mirrors](https://ziglang.org/download/community-mirrors/),
leaving any that sends less than 500 KB/s for 10 seconds, and then from ziglang.org.
If ziglang.org does not send its list of mirrors within 10 seconds, the script tries every mirror in the copy it carries.
A download from anywhere else that stalls for 30 seconds starts again, up to three times.
[`bootstrap.lock`](bootstrap.lock) supplies [Zig 0.17.1](https://github.com/roc-lang/roc/blob/0.1.0/build.zig.zon#L4),
Roc 0.1.0, its glue generator, and the platform's musl CRT
and libc. [`toolchain.lock`](toolchain.lock) supplies Rust, Cargo, Clippy, rustfmt,
the Rust standard library, Arch Linux's glibc, libgcc and zlib, which they run on,
Alpine musl, BusyBox and CA certificates, and the same Zig, which compiles C. Each lock selects its own read-only
action root at `.out/toolchains/<lockfile-sha256>/root/` in Six's user cache.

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
modules and exports a [`plan`](#a-plan-has-outputs-and-workflows) value—no `main!`,
command-line plumbing, JSON encoder, or stdout handoff. `Cargo.run` and `Cargo.binary` supply Cargo's
command, environment, manifest inputs, and output conventions.

A `Build(a)` is a pure description of work that ends in a value of type `a`.
`Build.task` ends in a `Built`, whose named outputs other tasks can use.
`Build.and_then` passes a build's value on, `Build.map` changes it, and
`Build.all` joins independent builds. `Build.artifact` refers to an output, and
tasks derive their prerequisite edges from those references.

### A plan can choose tasks from built data

`Build.read` ends in whatever a decoder finds in a task's output, so the next
step can depend on data that does not exist yet:

```roc
picked = Build.target(
	{ name: "//app:picked", group: "app", outputs: ["report"] },
	scan.and_then(|built| Build.read(built, "choice", parse_choice)).and_then(
		|choice| match choice {
			Fast => fast
			Full => compile.and_then(link)
		},
	),
)
```

Libraries own the decoding, so an app sees typed values.
[`Cargo.unit_graph`](platform/Cargo.roc) runs `cargo build --unit-graph` in the
sandbox and ends in a `UnitGraph`. `Cargo.compile` turns one of its units into
a `rustc` task for that crate and each library it links:

```roc
crates = Cargo.unit_graph(workspace).and_then(|graph| Cargo.compile(graph.root))
```

To compile every unit, pass `graph.units.map(Cargo.compile)` to `Build.all`.

`Build.target` names a build. A group can then select it, and tasks can use its
`outputs` before the data that decides it exists. The plan accepts only builds
whose value is known without reading data, so a build that reads needs a
target.

In [examples/cargo](examples/cargo), `app` depends on `formal`, which depends on
`words`, which depends on `itoa` from crates.io. Point `app` at `casual` in
`app/Cargo.toml` and `Cargo.lock`, and `six build crates` compiles `casual` and
`app`, reuses `words` and `itoa`, and never mentions `formal`. Changing it back
compiles nothing. An edit to a crate outside the graph reruns only Cargo's
planning, because the plan it writes is the same.

Build scripts and procedural macros work too. Cargo plans them as units of
their own: Six compiles a script, runs it in its package's directory with the
environment Cargo would give it, and reads the `cargo::` lines it prints before
it chooses the `rustc` command. `OUT_DIR` has the same path in every action
that uses it. If an edited script prints and writes the same as before, the
crates after it stay cached. A crate that both the binary and a macro use, with
different settings, is built once for each, as `//cargo:NAME` and
`//cargo:host:NAME`.

Scripts can compile C and C++, as those that use the `cc` crate do. `CC`, `CXX`
and `AR` name Six's pinned Zig, and a crate that links `c++` gets Zig's C++
standard library. A script may compile eight files at once, on any
machine. Scripts run without a network, and see only their package, the
outputs of the scripts they depend on, and `toolchain.lock`, which has a shell
but no CMake, Make, Perl or Python. If a script passes on the path of a file in
its own package, such as a header, the scripts after it see that package too.
Links in `OUT_DIR` become copies of what they name.

A profile's `lto` works as it does in Cargo: the binary optimizes its crates
together, while macros and build scripts stay out of it.

`Cargo.unit_graph` names the crate it refuses when a build uses a git dependency
or another registry.

`Cargo.android` plans a member's shared library for a phone's CPU:

```roc
bridge = Cargo.android({
	name: "//bridge",
	root: "rust",
	sources: ["src"],
	member: "bridge",
	features: [],
	cpu: Arm64,
	api: 24,
	ndk: { release: "r28c", sha256: "dfb20d396df28ca02a8c708314b814a4d961dc9074f9a161932746f815aa552f" },
}).and_then(|graph| Cargo.compile(graph.root))
```

The library needs the crate type `cdylib`, and the output `library` is a directory
that holds it. `cpu` is `Arm64` or `X64`, and `api` is the oldest Android API level
that it runs on. Zig compiles the C code, and only the C library comes from the
NDK, a download of about 700 MB. Libraries for both CPUs share the macros and
build scripts. These builds need Linux, because Six on Windows gives actions no
file that large.

`Cargo.format`, `Cargo.clippy`, `Cargo.build` and `Cargo.test` check one package the
way `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo build` and
`cargo test` do. `Cargo.ci_defaults` is a job of all four, named after the package:

```roc
core : Cargo.Member
core = { name: "//core", root: "core", sources: ["src", "tests"], member: "core", features: [] }

plan : Plan
plan = {
	workflows: [
		Ci.workflow("ci", { on: [Push("main"), PullRequest], jobs: [Cargo.ci_defaults(core)] }),
	],
}
```

`settings` gives Cargo values for its `--config` option that change what it plans,
such as a profile. This member compiles with line numbers as its only debug
information, and with the features that any member of the workspace asks of each
crate, so a crate that two members use compiles once:

```roc
lean : Cargo.Member
lean = { ..core, settings: ["profile.dev.debug=\"line-tables-only\"", "resolver.feature-unification=\"workspace\""] }
```

Rust and Cargo run on glibc, and so do the macros and build scripts of a build.
What a plan builds for x64 Linux, and its tests, use glibc too unless the member,
workspace or program says `libc: Musl`:

```roc
static : Cargo.Member
static = { ..core, name: "//static", libc: Musl }
```

A program for glibc loads the C library of the machine it runs on, which must be
glibc 2.34 or newer for Rust's own library. One for musl holds its C library and
runs on any Linux, and its crates build as for another target, so Six downloads
Rust's standard library for musl. Programs for ARM64 Linux always hold musl.

Each crate and each test program is an action of its own. An edit reruns its own
package's steps, all of which see its `sources`, and leaves the dependencies
cached. Clippy uses the libraries that the tests built. An action's `log` holds
what its tool printed, which Six shows when the tool fails. Tests also get a
loopback network and the certificate authorities in `toolchain.lock`. `Cargo.test`
refuses the integration tests of a package that also has programs.

A test program runs one test per CPU at once. If your tests mostly wait, let more run
with `Cargo.test_with(core, { threads: 8 })`.

On your own machine, rustc and Clippy reuse their work from the last build of each
workspace member, as in Cargo, unless the profile sets `incremental = false`. The first
build of a member takes longer, and the state can take a gigabyte for a large one.
[CI does without it](#a-tool-can-reuse-its-last-run).

Six finds the crates that `Cargo.toml` names as path dependencies, `[patch]` entries or
workspace members, and those that they name in turn, so a plan need not list them. It
does not find members that `Cargo.toml` gives as a pattern, such as `crates/*`; list
those in `sources`. If `sources` names parts of a crate, the build sees only those.
Files that no crate holds, such as a document that a test reads, reach every crate of
the workspace, but not its dependencies. Paths outside `root` start with `../`. [The
plan for loom-core](examples/repositories/loom-core/plan.roc) checks a crate with 450
dependencies.

A function cannot leave the program that defines it, so each choice becomes an
ordinary action that runs the configurer itself in the sandbox, as
`six-configure --expand`, with the names of the choices and their data mounted as
inputs. It replays only those choices and writes the chosen graph as `graph.json`.
A target that reads again after its first choice continues as `NAME#2`. The
action's key covers the configurer and the data. Editing `plan.roc` therefore
repeats the choices, which take milliseconds, while the tasks they choose keep
their own keys. The executor knows nothing of Roc functions or Cargo here: it
adds the tasks in `graph.json` to the running build and starts them.

These rules keep chosen graphs small and predictable:

- Names are local to a chosen graph. A task sees its siblings and the graphs
  around it, but not a graph chosen elsewhere, whatever order builds finish in.
- Identical tasks with identical dependencies are one node, whichever graph
  chose them, so two binaries share the crates they have in common.
- Every task a chosen build mentions runs, even if nothing uses its value.
- Builds in `Build.all` that read data proceed independently, each choosing its
  next tasks as soon as its own data is ready.
- Repeating a target shares its choices. Repeating an unnamed build that reads
  shares its tasks but makes each choice again, so name a build before reusing
  it. One join waits for at most 16,384 reads.
- A result that waits for the task that chose it fails with `DependencyCycle`.
- A build holds at most 16,384 tasks and 64 nested choices. Beyond that it
  fails with `GraphTooLarge` or `GraphTooDeep`. One `graph.json` is limited to
  16 MiB.
- Chosen tasks have the same power as `plan.roc`: they can read any file in
  the workspace. Treat the data that `next` reads as untrusted, and put only
  checked values into source paths.

### A build is for this machine or another

`six build` builds for the machine it runs on. `--target` names another: `x64-linux`,
`arm64-linux`, `x64-windows` or `arm64-windows`. A plan says nothing about it:

```sh
six build --target arm64-linux
```

What follows the target depends on the library:

- `Zig.executable` and `Zig.library` build for all four.
- `Cargo.unit_graph`, `library_graph`, `build` and `binary` build for x64 and ARM64 Linux,
  and fail for Windows. Macros, build scripts, `Cargo.run`, `test` and `clippy` stay on the
  machine that builds. `Cargo.android` names its own CPU.
- Pnpm, Elm and Dart tasks run on the machine that builds, and `node_modules` holds the
  native packages for its Node, whatever the target.
- A plain `Build.task` does what its command says.

A plan that runs a compiler itself reads the target with
[`Build.targeted`](platform/Build.roc):

```roc
hello = Build.targeted.and_then(|target| Build.task("//hello", "runtime", Run({
	toolchain: "bootstrap.lock",
	argv: ["/zig", "cc", "-target", Zig.triple(target), "hello.c", "-o", Build.output_path("hello")],
	...
})))
```

Under WSL2 on Windows, the machine is Linux.

### A plan can fetch pinned files

Actions have no network. `Build.fetch` downloads one file on the host instead,
checks its digest, and gives it to other tasks as the output `source`:

```roc
itoa = Build.fetch({
	name: "//crates.io:itoa@1.0.5",
	group: "app",
	url: "https://static.crates.io/crates/itoa/itoa-1.0.5.crate",
	digest: Sha256("fad582f4b9e86b6caa621cabeb0963332d92eea04729ab12892c2533951e6440"),
	unpack: TarGz({ strip: 1 }),
})
```

The digest is `Sha256` or `Sha512` in hexadecimal, `Integrity` in npm's
`sha512-` form, or `Locked` for one in [`six.lock`](#six-locks-what-nothing-else-hashes). It is the same download that package manifests declare, with the same cache in
`sources` in the user cache and the same unpacking rules. A cached file is checked again on
each build and needs no network, even when the action store is empty. Actions
mount it read-only and key on its digest, not its URL. It does not count toward
the 64 MiB input limit. A wrong digest fails with `SourceChecksumMismatch`.
Redirects fail, so use the URL that serves the file.

A task in `plan.roc` may fetch any URL it states. A chosen graph may fetch only
from the origins declared where data is read, and a choice inside it cannot add
more. A library can declare them, as `Cargo.unit_graph` does:

```roc
crates = choosing.with_origins(["https://static.crates.io"])
```

Any other URL fails with `UndeclaredOrigin` before a request is made.

Downloads that become ready together share one `curl` process, and so its
connections. A file that this process fails to get, unless the server refused it, gets
up to three more tries, each in a process of its own. With a `curl` older than 7.75, every
file gets its own process.

Six has no notion of a registry here. `Cargo.unit_graph` reads `Cargo.lock` with
`Build.read_source`, which is `Build.read` for a workspace file, and turns each
crates.io entry's name, version and checksum into a fetch. It mounts the crates,
and Cargo's own action links them into the layout that `cargo vendor` writes. Git dependencies and other registries are refused.

Six asks `git credential` once for a login to each host, and sends it if there is
one. If the server refuses that login, Six tries once without it. Whatever Git is set up with works, such as `gh auth
setup-git`, a keychain or a token file, and Git never prompts. A login for
`github.com` also covers the archives on `codeload.github.com`. No action sees the
login, no key or log holds it, and the file must still match its digest.

### A plan can build Zig, C and assembly

[`Zig.executable` and `Zig.library`](platform/Zig.roc) compile sources with the
pinned Zig. `link` takes a static library from any other task, and `system`
names libraries that Zig supplies, such as `c`:

```roc
program = library.and_then(|built| Zig.executable({
	name: "//app:program",
	group: "app",
	root: "src",
	main: "main.zig",
	sources: ["helper.c"],
	inputs: [],
	extra: ["helper.c"],
	link: [{ built, output: "libhelp.a" }],
	system: ["c"],
	optimize: Safe,
	output: "program",
}))
```

`Zig.c_program` compiles and links a C program with `zig cc`. `files` are the ones to
compile, and `inputs` has them and what they include:

```roc
tool = Zig.c_program({
	name: "//app:tool",
	group: "app",
	files: ["src/main.c"],
	inputs: [Build.source("src", "src")],
	flags: ["-DNDEBUG", "-lm"],
	output: "tool",
})
```

If the code is someone else's, `from` takes the URLs it comes from, so that Six says so
before it compiles it. The [Lua package](examples/packages/Lua.roc) does that.

Zig compiles its C library for each target that a program links it for, which takes
half a minute or more. So that is a task of its own, which every `Zig.c_program`, and
every `Zig.executable` with `c` in `system`, shares. `Zig.with_libc` does the same for an
action of yours that runs `zig cc`, given the flags that choose the library:

```roc
program = Zig.with_libc(
	Run({
		toolchain: "bootstrap.lock",
		argv: ["/zig", "cc", "-target", "aarch64-linux-musl", "-O2", "main.c", "-o", Build.output_path("program")],
		env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
		inputs: [Build.source("main.c", "main.c")],
		outputs: [Build.output("program", "program")],
	}),
	["-target", "aarch64-linux-musl"],
).and_then(|action| Build.task("//app:program", "app", action))
```

Name the target, and any of `-s`, `-Os`, `-pie`, `-shared` and `-lc++` that the command
has. If they do not match, Zig compiles what is missing, which takes the time again and can
give a different file each time.
[`libc.zig`](platform/libc.zig) makes the library's files the same on every Linux
machine, so the keys of the actions that link it are too. It compiles on all CPUs and
leaves out what varies: how Zig's threads interleave, and the random file names in debug
information for Windows. On a Windows host, threads still make the files differ.

`Zig.project` runs a project's own `zig build` as one action and keeps the
files it installs. Zig first compiles its build runner, which takes over a
minute, so a task shared by every project does that once. The project cannot
download Zig packages.

### Rust and Zig can link each other

[examples/interop](examples/interop) holds a Rust program that calls a Zig
library and a Zig program that calls a Rust one. `six build interop` builds
both. The plan passes each library on as a value:

```roc
rust_program = checksum.and_then(
	|built| Cargo.unit_graph(report).and_then(
		|graph| Cargo.link(graph.root, [{ built, output: "libchecksum.a" }]),
	),
)
```

`Cargo.link` is `Cargo.compile` with static libraries that other tasks built.
`Cargo.library_graph` plans a member whose crate type is `staticlib`, and
`Zig.executable` links the result. An edit to either library rebuilds the
program in the other language that links it.

A Zig program that links a Rust library names the system libraries `c` and
`unwind`, which Rust's standard library needs. Zig links musl into its programs,
so the Rust library says `libc: Musl`. `Zig.roc` knows nothing about Rust.

### A plan can run scripts with Oils

Toolchains differ in their shells: `bootstrap.lock` has none, and those with Node have
busybox's `sh`. [`Oils.task`](platform/Oils.roc) is `Build.task` for an action that runs
a shell of [Oils](https://oils.pub) instead, whatever its toolchain is. `Oils.osh` runs sh
and bash scripts, and `Oils.ysh` runs Oils' own language:

```roc
counts = Oils.task("//words:counts", "words", Run({
	toolchain: "node.lock",
	argv: [Oils.osh, "-euc", "set -o pipefail; sort words.txt | uniq -c > /tmp/out/counts"],
	env: [{ name: "PATH", value: "/usr/bin:/bin" }],
	inputs: [Build.source("words.txt", "words.txt")],
	outputs: [Build.output("counts", "counts")],
}))
```

Six compiles Oils 0.38.0 from its release with the pinned Zig, as one task that all your
repositories share. That takes a minute or two the first time. The result is one static
program, so a script never meets the host's shell, and an action's key covers the shell
that it runs.

Oils brings only what a shell has built in. The programs that a script runs, such as
`sort`, come from the action's toolchain. The program links the C library that Zig
supplies, whose `fnmatch` is musl's and cannot match bash's extended globs, such as
`@(a|b)`, so OSH refuses those.

`Oils.with_shell` gives the shells to an action that needs something else as well, such
as `Zig.with_libc`. `Oils.program` is the task that compiles Oils, for a plan that wants
the file `oils-for-unix` itself. The release is a download, so a build that [chooses
tasks from data](#a-plan-can-fetch-pinned-files) and gives them a shell lists
`Oils.origin` in its `with_origins`.

`Cargo`, `Pnpm` and `Pub` run their own scripts with OSH, and list that origin
themselves. What a project's own tools start, such as the scripts in a `package.json`,
still gets the `sh` of the toolchain.

### A plan can install and build a pnpm workspace

[`Pnpm.install`](platform/Pnpm.roc) runs the pnpm that `packageManager` pins.
Six downloads pnpm and each tarball in `pnpm-lock.yaml`, checks them against
their hashes, and serves them to `pnpm install --frozen-lockfile` inside the
sandbox, which has no network. pnpm itself lays out `node_modules`:

```roc
report = Pnpm.install({
	name: "//pnpm",
	group: "pnpm",
	root: "examples/pnpm",
	node: Build.ready("node.lock"),
	config: ["pnpm-workspace.yaml"],
	sources: [],
	scripts: ["build"],
	outputs: ["dist"],
	env: [],
}).and_then(|workspace| Pnpm.run(workspace, {
	name: "//pnpm:start",
	group: "pnpm",
	member: ".",
	args: ["--silent", "start"],
	modules: Shared,
	sources: [],
	inputs: [],
	outputs: [],
}))
```

`six build pnpm` builds [examples/pnpm](examples/pnpm). Each member's `scripts`
run as one cached action, after those of the members it links. An action sees
only its own member and the ones that it reaches, with their built `outputs`.
A checkout's `node_modules` and built files never reach it. `Pnpm.run` runs any
other command the same way, and a command in the root sees every member.
`inputs` hands it what other builds made. Commands share one read-only install, so
one that writes inside a package, as `elm-pages` does, needs `modules: Copied`.

The `sources` of a workspace are visible to all scripts, so changing one reruns
them all. Give a file that one command reads to that command instead.

It needs a version 9 lockfile, and pnpm 9, 10, 11 or 12 pinned in
`packageManager`.

Packages can come from any server that `https://` reaches, such as JSR, GitHub or
another npm registry. List `.npmrc` or `pnpm-workspace.yaml` in `config` if it names
registries, and add each server but npm's to the plan:

```roc
Pnpm.install({ ... }).with_origins(["https://npm.jsr.io", "https://codeload.github.com"])
```

A server must send the file itself, because Six follows no redirects. A `github:`
dependency works, as pnpm locks it to an archive. Six sends the
login that [Git has for a server](#a-plan-can-fetch-pinned-files), if any. It does not read
the tokens in `.npmrc`.

If the lockfile says `type: git`, pnpm would clone the repository, as it does for
Codeberg or an `ssh` address. Six gives it the host's archive of that commit
instead, over `https`. GitHub, GitLab, Bitbucket, SourceHut and any Forgejo or
Gitea server have such archives, and need their origin in the plan. An archive
lacks the files that the repository marks `export-ignore`. It lacks submodules too,
so pnpm 11 and 12 refuse a package that has any. A package with a `prepare` script
needs the workspace's permission, as it does for pnpm itself, and the script has no
network to install `devDependencies` from.

The lockfile holds no hash for these packages. pnpm 9 and 10 record none for GitHub
archives either, and `packageManager` may lack pnpm's own. For all of them, run
[`six lock`](#six-locks-what-nothing-else-hashes).

pnpm runs the install scripts of the packages that the workspace lists in
`onlyBuiltDependencies` or `allowBuilds`, and of no others, even if it sets
`dangerouslyAllowAllBuilds`. They have no network and no compiler. That is enough
for packages such as `esbuild`, `elm` and `lamdera`, whose scripts only link an
executable from a platform package that the lockfile pins. pnpm 9 also runs unlisted
scripts, so Six runs none for it. The workspace's own hooks, such as `prepare`, do
not run during the install. Name them in `scripts`, or call them with `Pnpm.run`.

A script that downloads a native module fails, unless the plan supplies the module.
`install_scripts` in `Pnpm.workspace` gives them environment variables and inputs. For
`better-sqlite3` 12, that is the variable `npm_config_better_sqlite3_local_prebuilds`
and a directory with an archive that Six built:

```roc
install_scripts: sqlite.map(|built| {
	env: [{ name: "npm_config_better_sqlite3_local_prebuilds", value: Build.input_path("prebuilds") }],
	inputs: [Build.artifact(built, "prebuilds", "prebuilds")],
}),
```

The [monorepo plan](examples/repositories/monorepo/plan.roc) has the rest. It compiles
the module with Zig, against the headers of the Node that loads it.

Six downloads the packages for the platform that the plan's Node runs on, and for any
others that `supportedArchitectures` in `pnpm-workspace.yaml` lists.

pnpm 11 needs Node 22.13 or later. The x86-64 `node.lock` that Six carries is
older, so name a release with `Node.release` or `Node.file`. pnpm 12 is a native
executable, and Six takes its hash from the lockfile, where `pnpm install`
records it, or from `six.lock` if the workspace sets `pmOnFail: ignore`. Packages always go in `node_modules`, even if the project sets
`enableGlobalVirtualStore`. pnpm 11 and 12 also check each locked package's age and
publisher against the registry. Six turns those checks off, because the sandbox
has no network, so run `pnpm install` with them on when the lockfile changes.

If `devEngines.runtime` makes Node a dependency, pnpm installs a small program in
its place that starts the plan's Node, which must be the release that the lockfile
pins. Nothing downloads Node twice. Deno and Bun are refused.

Six gives pnpm the directories and tarballs that `file:` and `link:` dependencies
name, and pnpm packs or checks them itself. Editing one repeats the install, and
then the scripts whose packages changed. A script also sees the directories that
its member reaches through `link:`. Paths outside the workspace are refused.
pnpm leaves symlinks out of the `file:` directories that it packs. List patch
files in `config`.

### A plan can run a Dart or Flutter project

[`Pub.workspace`](platform/Pub.roc) downloads the packages in `pubspec.lock` from
pub.dev and checks each against its SHA-256 there. Commands then run the real `dart
pub get --offline --enforce-lockfile` in a sandbox without a network, and then `argv`:

```roc
hello = Pub.workspace({
	name: "//hello",
	root: "",
	sdk: Pub.dart({
		version: "3.14.5",
		amd64: "c12faf4e7179d93dc156380066e5a7065bbc31e5ad2118e6f0747c25402d6dad",
		arm64: "01ba312da655bfdbf22792b25bf2608ca110a34f28fd3d9820597ea362f97eb8",
	}),
	sources: ["lib"],
	plugins: [],
}).and_then(|workspace| Pub.run(workspace, {
	name: "//hello:compile",
	group: "hello",
	directory: "",
	argv: ["dart", "compile", "exe", "bin/main.dart", "-o", "hello"],
	sources: ["bin"],
	inputs: [],
	outputs: ["hello"],
}))

plan : Plan
plan = { outputs: [Build.target({ name: "//compile", group: "runtime", outputs: ["files"] }, hello)] }
```

Every command reads the `sources` of the workspace, so list each workspace member's
`pubspec.yaml` and the packages that `path:` names there. Give files that one command
reads to that command. All paths are relative to the plan. A checkout's `.dart_tool`
and the command's own outputs never reach it.

Google publishes the SHA-256 of a stable release's Debian packages, for example in
`https://storage.googleapis.com/dart-archive/channels/stable/release/3.14.5/linux_packages/dart_3.14.5-1_amd64.deb.intoto.jsonl`.
The `payload` there is base64, and names the hash under `subject`.

Git packages and other package servers are refused. The [plan for
fvm](examples/repositories/fvm/plan.roc) compiles, analyzes and tests a
command-line tool with 100 packages.

For a Flutter project, use its SDK, which has its own Dart:

```roc
sdk: Pub.flutter({ version: "3.47.7", sha256: "af7455f540df951184c7953fbe3cf884766e7541dacf8571f9f582db03dd6230" }),
```

[Flutter's list of
releases](https://storage.googleapis.com/flutter_infra_release/releases/releases_linux.json)
has the SHA-256 of each stable one. The archive is 1.5 GB, and there is none for
ARM64 Linux. Commands can then run both `dart` and `flutter`, after a `flutter pub
get --offline`. Pass `--no-pub` to `flutter test` and `flutter build`, which would
otherwise ask pub.dev again.

Tests and `flutter build web` need nothing else, and work with Flutter 3.47 and 3.50.
Android and Linux desktop builds need compilers that Six does not supply. The [plan
for legacy_checks](examples/repositories/legacy_checks/plan.roc) analyzes and tests a
workspace of packages for Flutter.

`dart analyze` and `flutter analyze` run the analyzer plugins that
`analysis_options.yaml` lists. The analyzer resolves these apart from the project, so
`pubspec.lock` may not pin all of their packages. Pin the others in `plugins`:

```roc
plugins: [{ name: "flutter_hooks_lint_plugin", version: "0.8.1", sha256: "3894bc327a1d891a2fd6f8e250c5d332ec09ac7ed017939f24a121a10997d618" }],
```

`https://pub.dev/api/packages/NAME` has the SHA-256 of each version as
`archive_sha256`. The analyzer itself passes without a plugin that it cannot load. In
Six, the command then fails and names the missing package.

### A plan can use Six packages, from here or another project

To use a package of another repository, name the repository, a commit and the package:

```roc
lua = Package.use({ from: GitHub("acme/packages", "COMMIT"), name: "lua" })

plan : Plan
plan = { outputs: [lua] }
```

`six lock` records the hash of the repository's archive in
[`six.lock`](#six-locks-what-nothing-else-hashes), which you commit. After that,
`six build` builds the package, and so does `six build lua`. To update, change the commit
and run `six lock` again.

`lua` is a build like any other, so your own can read what it supplies, as in
`lua.and_then(|built| ... Build.artifact(built, "lua", "bin/lua") ...)`.
[`Package.use`](platform/Package.roc) has a few options for less common cases:

- `version: "^5.4.0"` chooses among several releases in the commit. The newest is the
  default.
- `directory` says where the repository's `plan.roc` is, if not at its root.
- `origins` lists other servers that its builds download from.

A package is any build with a name and a version. A repository lists the ones that
others can use in its plan's `exports`:

```roc
core = Cargo.unit_graph({ name: "//core", root: "", sources: ["src"], member: "core", binary: "core", features: [] })

exports : List(Package)
exports = [
	Package.new({ name: "core", version: "1.2.0", outputs: ["core"], build: |_| core.and_then(|graph| Cargo.compile(graph.root)) }),
]

plan : Plan
plan = { exports: exports, outputs: [] }
```

If packages from several repositories have to fit together, or your own need some,
[`Package.resolve`](platform/Package.roc) chooses one release of each for all of them:

```roc
resolved = Package.resolve({
	sources: [
		Here(exports),
		Project({ namespace: "acme/tools", url: "https://codeload.github.com/acme/tools/tar.gz/COMMIT", directory: "" }),
	],
	needs: [Package.require("app", "^1.0.0"), Package.require("acme/tools/core", "^1.2.0")],
})

plan : Plan
plan = { outputs: [Build.target({ name: "//core", group: "runtime", outputs: ["core"] }, resolved.and_then(|all| Package.build(all, "acme/tools/core")))] }
```

`six build packages` does this for the [packages](packages) of this checkout.

For those who know Nix: a `Build` is a derivation, `Cargo.compile` stands where
`buildRustPackage` does, `exports` is a flake's `packages`, and a `Project` is a
flake input.

The plan gives each project a namespace, and a project's packages find each other
there by their plain names. A `hello` in another project therefore never stands in
for a local `hello`. A local package names one from elsewhere in full, as in
`"acme/tools/core"`. The plan lists each project that it takes packages from, and a
project's own plan can list others for its own builds.

Roc can import any file it can see as text, so Six compiles another project's
`plan.roc` in the sandbox, as a cached action, and never with your plan. That plan may
import modules that lie beside it. Six then holds its builds to that project:

- They read the project's files where yours would read the workspace's. They cannot
  name your files or your plan's tasks.
- They use toolchains that Six carries, and not locks of their own.
- They download only with hashes that the project has, such as those in the `six.lock`
  beside its plan, from the servers of `sources`, or
  from the registries of Cargo, npm and Pub. Your plan lists other servers in the
  `origins` of `Package.use`, or `with_origins` after `Package.resolve`.

This needs a sandbox, so on native Windows a plan with a `Project` builds only with
`SIX_WINDOWS_ACTIONS=wsl`. Six unpacks only regular files and directories, so a
project's archive can hold symlinks to its own files and directories, which become
copies, and no others.

A project need not hold its packages' own files. Its builds can download other
people's releases, for software that has no plan of its own.
[examples/packages](examples/packages) is such a project, and builds Lua from its GitHub
repository.

The library keeps four things apart:

- A requirement says which versions would do: `1.2.3`, `^1.2.3`, or `*` for any.
- A package URL says which release was chosen, such as
  `pkg:six/acme/tools/parser@2.1.4`. `releases` lists them. Six defines this
  type, which the package URL standard does not have yet.
- A source says where files come from. `six lock` records the SHA-256 of each archive.
- An action's key says whether a result can be reused. It covers the package's own
  files and not the archive that they came in, so a new commit rebuilds only the
  packages that it changed.

The choice depends only on the plan and on locked or local files, so `six.lock` holds no
versions. Changing a commit in the plan is how to update.

[`PubGrub.solve`](platform/PubGrub.roc) makes the choice. It picks one release of each package for the whole plan, the newest that fit together.
If none do, it says why:

```text
Because b needs c ^2.0.0 and a needs c ^1.0.0, b and a cannot be used together.
Because the plan needs a ^1.0.0, b and the plan cannot be used together.
Because the plan needs b ^1.0.0, the plan's requirements cannot be met.
```

A package's `discover` can find more requirements. Six builds what it needs, runs
it, and chooses again, until nothing is left to discover. Only then do the other
packages build, since a later discovery could change which release they use. A chain
of packages in which each is discovered by the last can be about 60 long.

Six builds other people's packages from source, and names each one before it
compiles it, with its project. A build says with `Build.from` which other downloads it
compiles, and Six names those too, in your own builds as well. A cached result needs no
notice:

```text
  compiling packages:acme/tools/core@1.2.0 from github.com/acme/tools
```

Packages are built for [the build's target](#a-build-is-for-this-machine-or-another), like
everything else.

#### Download prebuilt results instead

A project can offer results that it built already, in the `prebuilt` of its plan. Six asks
before it compiles any of that project's packages, and builds what doesn't need them:

```text
github.com/acme/tools offers prebuilt results
  from       ghcr.io/acme/tools/six
  signed by  github:acme/tools#31792824 at refs/heads/main
  with       PetalNet/six/.github/workflows/publish.yml

  six trust github.com/acme/tools     download them
  six decline github.com/acme/tools   always compile from source
```

At a terminal, Six waits for a yes or no. Elsewhere the build stops, so a CI job must
run one of the two commands first. `six trust github.com/acme` answers for all of an
organization's repositories. The answers are in
`${XDG_CONFIG_HOME:-~/.config}/six/publishers`, and nothing in a repository can change
them. If a project later names another signer, Six asks again.

A yes trusts the signer, and not the server that stores the results. Six checks that
GitHub attests them for the repository, commit, branch and workflow that it expects,
and checks the SHA-256 of each file. A failed check fails the build. So does a missing
result, and `six build --compile acme/tools/core` then compiles that package in one
build. After a no, Six uses none of the results, even those that it has downloaded.

Six looks for the project's own results before yours, even if both have the same key.
Tools can write other bytes each time, and the project's later results fit only its own.

#### Publish prebuilt results

In the plan of a public GitHub repository, say where its results go and who signs them:

```roc
plan : Plan
plan = {
	exports: [core],
	prebuilt: At({
		from: "ghcr.io/acme/tools/six",
		github: 31792824,
		workflow: "PetalNet/six/.github/workflows/publish.yml",
		ref: "refs/heads/main",
	}),
}
```

`gh api repos/acme/tools --jq .id` prints the number for `github`, which stays the same
if the repository gets another name. `workflow` is Six's [publish
workflow](../.github/workflows/publish.yml), which signs. Call it from a workflow of your
own, at a commit that you have read:

```yaml
on:
  push:
    branches: [main]
jobs:
  publish:
    uses: PetalNet/six/.github/workflows/publish.yml@COMMIT
    with:
      version: RELEASE
      sha256: CHECKSUM
    permissions:
      contents: read
      packages: write
      id-token: write
      attestations: write
```

`version` is the tag of a [release](https://github.com/PetalNet/six/releases), and
`sha256` is the checksum of its `six-x86_64-linux`.

One job builds the group `runtime`, and another, which runs none of the repository's
code, signs and uploads the results. They go to `ghcr.io/OWNER/REPOSITORY/six` in lower
case, or to what you give the workflow as `from`, and the upload fails if the plan's
`from` is another place. GitHub makes a new package private, so make it
public once by hand. Until then, readers find nothing.

Readers get what the plan's packages make for x86-64 Linux. They must
use the same version of Six, or one that gives the same action keys. Each run starts
from the last results, and a commit keeps its first ones. Six keeps the record of those
in the repository's `.out`, so they never stand in for another repository's own. If several pushes wait, GitHub
builds only the newest, and the commits between have no results.

`six export DIR [GROUP]` is the part that writes the results, as an [OCI image
layout](https://github.com/opencontainers/image-spec/blob/main/image-layout.md). It
refuses to run where Six cannot set the host name that actions see, as in Docker by
default, since a tool could record that name in a result.

#### What a package says

[`Package`](platform/Package.roc) documents each field, and
[Packages.roc](Packages.roc) has the packages of this checkout. `Package.new` fills in
what a package leaves out, so that one list can hold different ones. `outputs` names
what the build's result supplies, which is `result` if a package does not say.

`needs` lists other packages. `build` gets them built, and puts what it wants of them
where it wants it. A build that links a C program is faster with
[`Zig.with_libc`](#a-plan-can-build-zig-c-and-assembly):

```roc
Package.new({
	name: "app",
	version: "1.0.0",
	needs: [Package.require("parser", "^2.1.0")],
	build: |needed| Build.task(
		"//app",
		"package",
		Run({
			toolchain: "bootstrap.lock",
			argv: ["/zig", "cc", "app.c", "deps/parser.a", "-o", Build.output_path("result")],
			env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
			inputs: [Build.source("app.c", "app.c"), Build.artifact(Package.at(needed, "parser"), "result", "deps/parser.a")],
			outputs: [Build.output("result", "result")],
		}),
	),
})
```

Versions are numeric `major.minor.patch` releases. An exact version pins all three
numbers. A caret allows compatible upgrades: `^1.2.3` stops before `2.0.0`, `^0.2.3`
before `0.3.0`, and `^0.0.3` matches only `0.0.3`.

`discover: With(|needed| ...)` is a build too, whose value is more `needs`. It gets
the same packages that `build` would, and `build` then gets what it found as well.

In this checkout, `config` produces the string `"hello"`. The C preprocessor reads
that artifact in [welcome](packages/welcome/main.c) and requests `hello`, whose
own scanner requests `world`. Change `ARRIVING` to `0` in
[config.c](packages/config/config.c) and run `bash run.sh packages` to get
`Goodbye!` without building `hello` or `world`.

Unlike the [evaluation-time Nix
example](https://fzakaria.com/2026/12/12/poor-mans-dynamic-derivations), discovery
runs as a cached, network-isolated action, whose inputs can come from the same
build.

### Six locks what nothing else hashes

Some downloads have a hash nowhere: an `elm.json` names exact versions and no more, and a
plan names only the commit of another repository. `six lock [GROUP]` builds the group, and
adds the SHA-256 of each such download to `six.lock` beside the plan, trusting what the URL
serves that once. Commit the file. `six build` refuses a download without a hash there, and
neither command replaces one. To trust a URL again, delete its line.

A library asks for this with the digest [`Locked`](platform/Build.roc), and the plan's
origins still limit where it may download from. Hashes that a `pnpm-lock.yaml` or
`Cargo.lock` has stay there.

[`Elm.home`](platform/Elm.roc) uses it to lay out the package cache that `elm`,
`lamdera` and `elm-review` expect, from GitHub, where Elm's own registry sends
them, and from Lamdera's server for its one package. Give it to a task as an input,
and name that directory in `ELM_HOME`. A tool that compiles an `elm.json` of its own
may want more packages, which go in `extra`. The [plan for
dotdev](examples/repositories/dotdev/plan.roc) builds an `elm-pages` site this way.

Tasks chosen inside `and_then` cannot add origins, so give each ecosystem a
`Build.target` of its own, as that plan does with `//elm`.

### Any repository can have a plan

`six` carries its Roc platform and the locks `bootstrap.lock`, `toolchain.lock`,
`node.lock` and `node-glibc.lock`. A `plan.roc` elsewhere names the platform that
Six writes to `.out`. For a task's `toolchain`, a lock of the same name in the
repository wins, but Six always compiles `plan.roc` with its own Roc:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }
```

A task's `toolchain` can also be the text of a lock, which is what
[`Node.release`](platform/Node.roc) returns for any task that needs Node.

`Build.no_toolchain` is a lock that pins nothing. Its actions see only their inputs,
so the program that they start is one of those, and needs no loader.
[examples/bootstrap](examples/bootstrap) starts that way from a seed of 181 bytes, and
builds a full-source bootstrap as Guix and live-bootstrap do, up to GCC 10.5.0 and the
Oils shell: one sandboxed action for each command at first, and then one for each
package. `Build.inputs_as_root` also pins nothing, and makes the inputs the root of
the sandbox in place of `/tmp/work`: the input `usr/bin/cc` is the program
`/usr/bin/cc`, and the action starts in `/`. That is for a tool that looks for its
files at fixed paths, as a compiler that an earlier action built does. No input can
be in `proc`, `dev` or `tmp`, and Windows has no such actions. There, a `Build.overlay`
with the path `""` lays a `Build.tree` on the root itself. Several are the layers of a
file system: each step of the example installs into its own tree, and the steps after
it see them all in `/usr`. A file `.wh.NAME` in a layer removes `NAME` from the layers
before it, as in an OCI image, which is how a step uninstalls a package. Where
bubblewrap can make an overlay mount, the layers are its lower directories and the
action writes above them, so that none is copied. Six tries one such mount, and copies
the layers into the root where the host refuses it, as a container often does. The
action sees the same files either way. In a mount it cannot `rename` a directory that a
layer has, which `mv` does by copying. These actions run as the user 0, without its
powers, since scripts that install a system expect it.

The same plan runs on ARM64 Linux, where `NAME.lock` means its ARM64 sibling
`NAME-aarch64.lock`. Six carries siblings for `bootstrap.lock`, `node.lock` and
`node-glibc.lock`. A repository with its own lock needs its own sibling, or the
build fails there. Install `six` on ARM64 with `bash prototype/run.sh install`. The Cargo and Zig
libraries, this checkout's own plan and its checks need x86-64.
`Pnpm` plans work on both CPUs from one `pnpm-lock.yaml`.

The custom [`platform/main.roc`](platform/main.roc) requires
`Plan` and hands it to the Zig host through a structured hosted
function. [`host.zig`](host.zig) uses generated ABI layouts, copies values into
Zig-owned storage, and recursively releases the transferred Roc values. Its
Roc allocator checks for leaks on every configuration.

## The executor owns the configurer

Following the configurer/maker split from the
[June 30 Zig devlog](https://ziglang.org/devlog/2026/#2026-06-30), every build
goes through the [executor](executor.zig). It checks that the plan uses
[Six's own platform](#trust-and-limits), runs the pinned `roc build` on
`plan.roc`, then runs `.out/six-configure .out/plan.json`.
The configurer writes the host's Zig-owned copies of the plan to that file, copied
before the Roc values are released; the Roc app never encodes anything, and the
configurer's stdout and stderr stay human-facing, forwarded with Roc's
diagnostics from `.out/configure.log`. Both steps run in a sandbox with a
clean environment, except on Windows itself.
There is no in-process build path: the linked Roc executable cannot run
actions.

The executor validates each configured plan before adopting it: every
dependency resolves, no cycle exists, and every artifact input names a declared
producer's output. A server retains the adopted plan as a numbered generation.
An identical plan keeps its generation; a different one reports added, changed,
removed, and unchanged tasks. A Roc compile error, failing configurer, or
invalid plan fails that build and leaves the previous generation in place.
Sandboxed tool output is captured to `.out/work/<key>.log` and forwarded to the
client, which gets the last MiB of a longer log and its path. A server logs a failed build, malformed request, or vanished client and
serves the next request; a build whose client disconnects still runs to
completion and fills the cache.

Whichever process executes, a server for its lifetime or a one-shot `six build`
for one build, holds an exclusive lock on `.out/executor.lock`. A second
one-shot build waits for it, and `six serve` refuses to start while it is held.
The kernel releases the lock when its holder dies, so after a crash the next
`six build` can proceed. `six serve` replaces any stale socket.

The server creates the Unix socket with mode 0600 and checks the `SXR9`
protocol version. Each incoming request and each outgoing frame has a two-second
transfer deadline. Groups are limited to 4 KiB and plans to 16 MiB. The server
handles one request at a time. A running compiler or action has no wall-clock
deadline; a stuck tool can still block the queue. The server does not start
automatically, watch files or reload its own binary.

## Builds send events

The terminal view and `--json` both read the events that a build sends while it runs.
With `--json`, `six build` and `six ci` print one JSON object per line, and nothing else
on standard output:

```text
$ six build --json
{"time_ms":0,"event":"begin","version":1,"group":"runtime"}
{"time_ms":43,"event":"ready","jobs":8,"downloads":16}
{"time_ms":43,"event":"task","id":0,"name":"//app:generate","kind":"action","deps":[]}
{"time_ms":43,"event":"task","id":1,"name":"//app:server","kind":"action","deps":[0]}
{"time_ms":43,"event":"check","id":1,"group":"runtime"}
{"time_ms":61,"event":"started","id":0}
{"time_ms":412,"event":"output","id":0,"text":"   Compiling generator v0.1.0\n"}
…
{"time_ms":9120,"event":"done","ran":2,"cached":0,"results":[{"id":1,"parts":[1]}],"links":[{"name":"six-demo","path":"result/six-demo"}]}
```

[`events.zig`](events.zig) describes each event and the order that they come in. Match
tasks by `id`, because two choices can each name a task alike. Ignore any event or field
that you do not know. `version` changes only when an existing one does.

Six records how long each action takes in `.out/times.json`, by task name. A `task` event
has the median of the last ten runs as `expected_ms`, if the action has run before in
this workspace. Six leaves out failures and cache hits, and forgets an action that has
not run for 90 days.

A server sends each event in a frame tagged `V`, and the client shows it.

## CI shows what each check came to

Without a terminal, a build prints a line when an action finishes, and nothing about
those that still run. In GitHub Actions, Gitea and Forgejo, which set `GITHUB_ACTIONS`,
Six folds the log of each action that succeeds, and leaves out that of a dependency,
such as a crate from crates.io. `Build.quiet` does the same for your own actions. Six
shows the last 200 lines of a failed action's log and folds what comes before. Elsewhere
it prints the whole log of a failure and none of a success.
On those three, the log has the colors of a terminal, unless `NO_COLOR` is set. Commands
that a tool prints, such as `::error::`, reach the CI server unchanged.

Each component has a color of its own, the same in every build: a package such as
`loom-core` in `cargo:loom-core@0.1.0/clippy`, or else what comes before the first colon.
There are six, so two components can share one. Versions are yellow, times cyan and
punctuation gray.

Tools run without a terminal, so Six's libraries for Cargo, pnpm and Zig ask them for
colors. The outputs named `log` and `six build -v` keep these, and other plain text leaves
them out. For your own actions, ask with a tool's option or a variable such as `FORCE_COLOR`.

Six reports one check per job of a workflow, such as `ci/lint`, or one per target if
`six build` names another group. A check passes, is cached, fails, is blocked by a
failure in something that it needs, or does not finish because of `--fail-fast`. A job
fails if anything in it does, so two jobs that need the same broken build both fail.

- If `GITHUB_STEP_SUMMARY` names a file, Six adds a table of checks to it, then the end
  of each failure's log and a command that reproduces it. GitHub allows 1 MiB per step,
  so Six leaves out what does not fit.
- `--junit FILE` writes the same checks as JUnit XML, for `six build` and `six ci`. A
  blocked check counts as a failure there, and one that did not finish as skipped.

```sh
six ci push main --junit reports/six.xml
```

`-v` prints the plain log instead of events, so it writes no summary and refuses
`--junit`. With `six serve` or `--remote`, the `six` that you start folds the logs and
writes both files. A remote build that never starts, such as when SSH cannot connect,
leaves no files. [`report.zig`](report.zig) makes them from the build's events.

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
determine which actions run. Six runs one action per available CPU, up to
eight by default. Set `SIX_JOBS` to a number from 1 through 256 to override
that limit. When more actions are ready than may run, the one that the longest chain of
work waits for goes first, by the times in `.out/times.json`. Until a choice is made,
that chain counts how long what it chose took in earlier builds. On Linux it also keeps the
CPU: while its tool runs, the tools of actions with less behind them get a lower
priority, so they use what that one leaves. A tool keeps the lower priority until it
ends. A lower priority does not keep a tool off the second CPU of a core, where it
takes about a third of the first one's speed. So where a core has several CPUs, the
other tools also keep off one core while the build waits for the chain and not for
CPUs: while the chain takes longer than all the work that is left would, shared out
among the actions that may run at once. Downloads have a limit of their own, 16 or `SIX_DOWNLOADS`, so a slow one
does not hold up a compiler. Retries, and downloads that become ready later, can briefly
exceed it. For a persistent executor, set both when starting `six serve` and
check them with `six status`. Each action has separate input snapshots
and logs. The executor prints each log on completion. For each action, bubblewrap mounts the pinned toolchain tree
read-only as the root, mounts only declared source files and dependency outputs
under `/tmp/work`, disables network access, clears the ambient environment, and
runs the declared command. Every action sees user and group 1000, the host name
`localhost` and umask 022, whoever builds it and wherever. Docker's default system
call filter forbids setting the host name, so actions there see the container's. On
a miss the executor mounts private, writable copies of the bytes it hashed, so tools
may write beside their sources, and gives the action fresh output space.

#### A tool can reuse its last run

`RunAgain` is `Run` for a tool that is faster when it finds what its last run left, such as
a compiler. `Build.state_path` is then a directory that stays between runs with the same
`state` in this workspace, and `argv` gets the arguments in `again`:

```roc
RunAgain({ state: "app", again: ["--cache", Build.state_path], toolchain, argv, env, inputs, outputs })
```

The result can depend on what the workspace built before, so nobody else gets it. It has
a key of its own, and Six prefers a result that was made without state. `RunAgain` is a
plain `Run` where others rely on the results: if `CI` is set to anything but `false`, with a
cache server, in `six export`, in a `--remote` build, and in code from other projects.
It is one on Windows too.

If a tool trips over its state, delete `incremental` in the user cache. With `CI=1` before
the command, Six builds without it.

### All repositories share one store

The store is in Six's user cache, `${XDG_CACHE_HOME:-~/.cache}/six`, or
`%LOCALAPPDATA%\six` on Windows. An action that any of your repositories has run is a
cache hit in all of them. The cache holds everything that a fresh checkout needs, so CI
can save and restore that directory alone.

The store is content-addressed. Six stages an action's named outputs in `work`, hashes
each one, syncs it, and renames it to `store/<digest>/<name>`, where the digest covers the
output's name, bytes and execute bits. Then it writes `actions/<key>`, which lists the
outputs that the action made. Actions that make the same output share one copy. A failed
collection publishes nothing. If an output is missing from the store, the action that made
it runs again.

The syncs keep a loss of power from leaving a record of outputs that the disk never got.
Each one waits for the disk, which is slow while a toolchain installs or a compiler writes.
A CI server's machine is thrown away after its job, so if `CI` is set to anything but
`false`, Six does not sync.

Any number of builds can use the store at once. Six holds a file lock for each action that
it runs, so a second build that needs the same action waits and takes the result. The
first result for a key stays. Scratch space is in the cache too, so your repositories can
be on another file system.

Six cleans up its cache by itself, at the end of a build and at most once a day. It
deletes each output, download, toolchain, tool's state and copy of a remote workspace that
no build has used for 30 days, and says how much space that freed. A build uses whatever
it finds in the cache, even if it runs nothing. Whatever a `result` link leads to stays,
however old it is, until you delete the link. A cleanup also deletes the scratch space and
lock files of builds that died.

If the disk has less than 5 GiB free, or a twentieth of a small disk, any build also
deletes what was used least recently until twice that is free. It keeps what builds used
in the last day.

A cleanup never waits for a build: if another one is running, a later build cleans up.
With `SIX_WINDOWS_ACTIONS=wsl`, the cache of the WSL user gets the 30-day cleanup too.
You can also delete the whole cache while no build runs, and Six then builds everything
again.

The key covers what the tool can see: its command, environment, input paths and
their bytes, declared outputs, toolchain lockfile and a versioned execution policy. It
leaves out the names of tasks and of files outside the sandbox, so renaming a task
runs nothing. A task that chooses others does read their names. A consumer hashes the
**artifact bytes it uses**, not its producer's action key, so a producer that runs
again and makes the same bytes stops the rebuild there. Artifact inputs must name
outputs of explicit prerequisites. No live host `/usr` is mounted. Both `test` and `docs` run a
private copy of the runtime binary in the sandbox. The test compares its output
with the uppercased source and publishes `test.txt` on success. The docs action
captures the actual output in a standalone `README.md`.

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
and outputs are regular files or directories of them, with at most 64 MiB of
workspace input per action, where Windows counts artifacts too. Keys cover each file's relative path, bytes and owner
execute bit; empty directories are dropped. An input may nest inside a
directory input only where that directory has no files, such as downloads in an
ignored `node_modules`. A symlink inside a source directory reaches the sandbox
as the same symlink, and its key covers the link's text. Six never follows one:
a link that leads outside the action's inputs dangles in the sandbox, and no
input or output may sit beneath a link. A source that is itself a symlink, a
special file, and on Windows any symlink, is an error.

`Build.source_without` leaves out some of a directory's paths, and
`Build.overlay` adds the files of an output directory among those that other
inputs put at the same path. From a `Build.tree`, it copies each entry, links too, in
place of what an earlier overlay put there, and sets each file's modification time to
the Unix epoch. No entry can be where another input is, or beneath a link. `Build.outline` is a directory for a tool that only asks
which files there are, as Cargo does to plan a build: every file is there but empty,
except those whose name you list or that lie under a directory with such a name. An edit
to the other files does not repeat the action. Prefer these helpers to writing `Source`, `Artifact`
and `Output` records, which must state every field: `exclude`, `overlay`, and
`tree`.

Outputs must not contain symlinks, except in `Build.tree`. It keeps an output
directory as the tool wrote it, including its links. In the store its
directories have the mode 0755 and its files 0755 or 0644, each file has one
name, and everything is as old as the Unix epoch, so that an action sees the
same tree mounted as copied. Later actions key
on the tree's digest and mount its entries read-only in place, so it does not
count toward the 64 MiB limit. They can add entries beside them, such as
`node_modules/.cache`. Six does not hash a stored tree again on later builds.

#### A cache server shares results between CI runs

`SIX_CACHE_SERVER=http://127.0.0.1:PORT/PATH` names a server on the same machine that
keeps results for later machines, such as one that a CI action starts. Six asks it for
each action that the store lacks, and gives it what each new action made:

- `GET PATH/actions/KEY` answers 200 with an archive, or 404. It can also honor a `Range`
  header with 206, which lets Six leave large files there.
- `PUT PATH/actions/KEY` takes that archive. Six waits for the answer, so a server should
  answer before it sends the archive on.

The archive is a `.tar.gz` that starts with `record`, which has the key and the digests of
the outputs, and then holds every output of the action in `outputs`. Six hashes what it
unpacks, and runs the action itself if the archive is damaged. If the server stops answering,
the build goes on without it.

Six first asks for the first 64 KiB. That is all of a small archive. Of a larger one it is
enough to know the digests, which the keys of later actions need. The rest comes once a tool
that runs reads the files, or for `result`. `six ci` makes no such link, so when nothing
changed it brings no large file. A pinned download and a toolchain also wait until a tool
needs them. If the server has lost the files by then, Six runs that action after all.
While a toolchain installs, Six goes on asking the server about the other actions, and
fetches the files that the first tools will read.
An action that uses only a part of another's output, such as one file of a directory, needs
the files to compute its key.

An action that waits for the server does not hold up a compiler: up to `SIX_DOWNLOADS`
more actions than `SIX_JOBS` can wait at once. When a tool ends, the most urgent action that
can start gets its place among the `SIX_JOBS`, even if a less urgent one has waited for a
place longer. The server gets what the tool made after that, two results at a time, so
what waited for the tool starts before a large result is packed and sent. The build ends
once the server has them all.

Six gives the server only what it built itself, and not what came from a
[publisher](#download-prebuilt-results-instead), which that cache already holds. In Docker by
default it gives nothing, since actions there see the container's host name.

Nothing signs these results. Six trusts them as it does its own store, so the server must
keep what untrusted builds send apart from the rest. A plan cannot set the variable,
and Six does not support it on Windows. `six export` ignores the server, but would
publish results that an earlier build took from it, so publish from an empty user cache.

## Trust and limits

Six compiles `plan.roc` and runs the result in a bubblewrap sandbox. It has no network,
sees no files but the workspace and Roc, and can write only to `.out`. So a file import,
as in `import "../notes.txt" as notes : Str`, fails if it leads out of the workspace
through `..` or a link, in the plan, its modules or a package. The workspace is the
directory that holds `plan.roc`. Six refuses Roc packages from a URL or from outside the
workspace with `ForeignPackage`, so copy a package into the workspace to use it. Roc's
cache is in `.out/roc-cache`, so no repository can change what Six compiles for another,
and the first build in each workspace takes about a second longer.

A Roc platform brings its own machine code. So before it runs Roc, Six reads the plan's
`app` header and refuses every platform but its own, `.out/platform/main.roc`, which it
writes again for each build. Six's checkout names `platform/main.roc` instead, and each file there must
match the copy inside `six`. After editing the platform, run `bash run.sh`.

Six chooses the Roc that compiles the plan by a lock that it carries, and
runs only toolchains that it unpacked itself in the user cache. It ignores any in the
workspace. A repository can supply locks for its tasks. Six downloads their archives
on the host, checks them, and unpacks each in a bubblewrap sandbox, where the
`install.sh` of a generic `.tar.xz` also runs. That sandbox has no network, sees the
host's `/usr` but no home directory, and can write only to the new toolchain. Unpacking
uses the `tar`, `gzip`, `xz`, `zstd` and Bash in `/usr` or `/bin`.

Six refuses to build if `.out`, or a file or directory that it writes there, is a link,
which could lead to a file such as `.git/config`.

Six uses no results that come with a repository, which could forge them. The store is in
the user cache, and a sandboxed plan or action cannot write to it. An `.out` still holds
what only its own workspace may use: Roc's cache, the analyzed graph, and the records of
published results. Six uses those only from an `.out` that it made itself. It marks its own
`.out` with the file `owner`, and records that file's inode and change time in the user
cache, which no copy of the file shares. In any other `.out` it deletes `actions`,
`published`, `roc-cache` and `graph.bin`, and says so. This happens
once if an `.out` has no mark, if you copy or restore a workspace, or if you clear the
user cache.

A commit could also change an `.out` that Six made. So while Git tracks any file there,
each build drops them. Six cannot notice other programs that change `.out`, so do not
unpack an archive from someone else over a workspace.

Native Windows has no sandbox. A plan there can run any program that its lock pins, with
your rights. A file import can also read any file that you can, and the plan can put the
text in a download's URL. This happens even if you only run `six` to list the groups.
An action there can also change the store, and so the results that your other
repositories use. Set `SIX_WINDOWS_ACTIONS=wsl` to compile the plan and run its actions in
WSL2's sandbox.

The action is isolated from the host filesystem, but that does not promise
bit-for-bit reproducible output: kernel behavior, CPU, clock, randomness, and
non-deterministic tools still matter. Six trusts the user cache, and does not hash a
stored output or an unpacked toolchain again on later runs. Every repository would get a
change to a file in `result`, so Six makes stored files read-only, except those of kept
trees such as `node_modules`. A copy of such a file is read-only too, until you run
`chmod u+w` on it. Restore a cache in CI only if trusted
builds saved it. Keep the cache outside every repository. There is no
scoped lockfile, remote execution of single actions, OS activation, or CI emitter. Sandboxing
requires Linux and bubblewrap.

Keep `.out` and the user cache private. Their advisory locks cover cooperating executors
of one user. Do not share the store between users or use this server as a multi-user
service. The [GitHub Actions workflow](../.github/workflows/ci.yml)
runs `bash prototype/check.sh` on GitHub; an Amp-only remote needs a separate
CI runner to invoke the same command.
