# Six: a build executor and package manager

Six builds itself and a Cargo demo from [one pure Roc plan](plan.roc).
It also builds [local packages](six.json) that discover dependencies at build time.
Use a trusted checkout on a local filesystem with Linux user namespaces,
`flock`, and atomic directory rename. The executor and server share a store.

Install Bash, bubblewrap (`bwrap`), curl, GNU tar, xz, zstd, coreutils,
`cmp` and `flock`. No system Zig or Roc is required. The checks also use
Python 3.9+, OpenSSL, native Cargo/Rust and a C linker.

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

## Adopt Six in a repository

Install the package executor, a single static binary, onto `PATH`:

```sh
bash prototype/run.sh install          # copies .out/six to ~/.local/bin/six
bash prototype/run.sh install /usr/local/bin
```

Then, at the root of an existing repository:

```sh
six init sample
six package --locked
git add -A && git commit -m 'Build with six'
```

`init` creates a Zig executable in `app/`, the workspace and package manifests,
a lockfile and the compiler locks for every supported Linux host. It adds `.out/`
to `.gitignore`, creating that file if needed, and refuses to overwrite other
files. Run the printed result to see `Hello, Six!`.

A fresh clone needs only the installed `six`. The first build that needs a
toolchain lock assembles it from its pinned, checksummed archives in
`${XDG_CACHE_HOME:-~/.cache}/six`, then links it into the clone's private
`.out/toolchains`. Later clones and workspaces reuse the cached tree, and
identical sources produce the same action keys in every clone. `six fetch`
fills the toolchain and source caches; `six package --frozen` never downloads
and asks for `six fetch` when a toolchain is missing.

`six add NAME@VERSION` adds a direct dependency to the local workspace root
package. The release must be available in the workspace or its pinned registry.
For example, in `prototype/`, `six add world@^0.2.0` makes `world` available
to `welcome` directly. Six resolves and runs discovery before writing the
manifest and refreshing the entire lockfile. `six update` refreshes the same
graph without editing the manifest, just like `six lock`. Neither command
changes the registry digest.

### Adopt a pnpm project

In a repository whose `package.json` pins pnpm 9, 10, 11 or 12 in
`packageManager`, add this `plan.roc`. It installs with that pnpm, builds each
member's `build` script as a cached action, then runs the root's `test` script:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

tests = Pnpm.workspace({
	name: "//app",
	group: "app",
	root: "",
	node: Node.file(".nvmrc", Musl),
	pins: "",
	config: ["pnpm-workspace.yaml"],
	sources: [],
	scripts: ["build"],
	outputs: ["dist"],
	env: [],
}).and_then(|workspace| Pnpm.run(workspace, { name: "//app:test", group: "app", member: ".", args: ["test"], modules: Shared, sources: [], inputs: [], outputs: [] }))

plan = [Build.target({ name: "//test", group: "runtime", outputs: ["log"] }, tests)]
```

Drop `pnpm-workspace.yaml` from `config` if the repository has none, and add
`.out/` to `.gitignore`. Then `six build` runs it. [How pnpm plans
work](#a-plan-can-install-and-build-a-pnpm-workspace) covers what each action
sees.

[examples/repositories](examples/repositories) holds complete plans for six public
repositories: a 20-member workspace, a single package, a Nuxt site's command-line tool
and the specs that use its packages from JSR, an Elm site whose packages run install
scripts, a Dart command-line tool, and packages for Flutter.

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

A toolchain lock whose first line is `# host windows-x86_64` or
`# host windows-aarch64` pins one zip archive of Windows tools:

```text
# host windows-x86_64
b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e https://ziglang.org/download/0.17.1/zig-x86_64-windows-0.17.1.zip
```

`six.exe` downloads it with Windows curl, checks the hash and unpacks it into
`.out/toolchains/DIGEST/root` without its top-level directory. Its actions run
on Windows itself, with no WSL2, and build for that host. Recipe paths keep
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
a bubblewrap action's. Links in package layouts need the Linux sandbox and
fail with `LinkNeedsLinuxSandbox`. Linux refuses these locks with
`ToolchainNeedsWindowsHost`.

`six init` writes `windows-x86_64.lock` and `windows-aarch64.lock`. On
Windows, a recipe naming `bootstrap.lock` uses the host's native Zig lock when
the workspace has one, and WSL2 otherwise. Set `SIX_WINDOWS_ACTIONS=wsl` to
run those recipes in bubblewrap under WSL2 anyway, for full isolation and the
same action keys as Linux; `native` is the default.

### Roc plans run on Windows too

`six build` and `six pin` read a repository's `plan.roc` on Windows, with the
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
`/tmp/work/tool.exe`. `Zig.roc` builds for Linux in both modes, while `Package.resolve`
takes a `target`, such as `x86_64-windows-gnu`. This checkout's own plan builds only
on Linux.

`Pnpm.roc` works in WSL2. A `node_modules` needs Linux links and execute bits, so the
store on Windows keeps one as a tar archive, whose digest is the one that the
directory has on Linux. The first action that uses it unpacks it into `six/trees` in
the WSL user's cache, where later actions mount it. Six unpacks it again if you delete
that directory. A native action that keeps a directory's links fails with
`TreeOutputUnsupported`.

## Run the package CLI on Windows with WSL2

`six.exe` manages the workspace, lockfile and cache on Windows. It uses
Windows system curl for downloads. On a cache miss it runs the scanner or
compiler inside bubblewrap in the default WSL2 distribution. There is no
unsandboxed fallback. A root recipe with a `{target}` argument builds for
Windows by default. A recipe without one, such as a Node build, produces the
same Linux output as on Linux and shares its cache entries. The server requires
Linux.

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
.\.out\six.exe package --locked
.\.out\six.exe package --frozen
```

The check creates a temporary workspace, builds from its member directory,
checks the cache hit and runs the executable. It then does the same with a
[Roc plan](examples/windows/plan.roc). With `wsl`, both run their actions in WSL2,
followed by a [pnpm plan](examples/windows/pnpm.roc), and without it, natively. The
package commands build
the dynamic example. Keep the WSL toolchains in place and use one host
per workspace: the Windows and Linux store locks are independent.

## Cross-compile packages for Windows and Linux

From the repository root, `bash prototype/run.sh package --locked` installs
the executor and builds the example for the host. The package executor has
Linux x86-64, ARM64 and RISC-V 64 bootstrap paths. Roc plans build on Linux
x86-64 and ARM64. The Cargo and Zig libraries, the self-build and the full check
suite require Linux x86-64.

From `prototype/`, select a target for the package graph:

```sh
.out/six package --locked --target windows-x86_64
.out/six package --locked --target windows-aarch64
.out/six package --locked --target linux-aarch64
.out/six package --frozen --target linux-riscv64
.out/six package --target linux-x86_64
```

The Windows targets use Zig's bundled MinGW toolchain. Copy `result.exe`
from the printed store directory to a matching Windows machine.

Put `{target}` in a build recipe argument, as in
[welcome](packages/welcome/six.json) or `-Dtarget={target}` in the
[Lua example](examples/lua/lua/six.json). Six substitutes the Zig target triple,
such as `x86_64-windows-gnu` or `aarch64-linux-musl`. The root
recipe must opt in for an explicit foreign `--target`. Dependencies without the placeholder
stay native so data and build tools can be reused. Scanners always run on the
host. Six does not run foreign executables or infer compiler flags.

`lock`, `update` and `fetch` accept the same `--target` option. A lock pins
packages, not binaries. Targets can share it when discovery selects the same
dependencies. If a scanner reads target-specific data and selects a different
graph, `--locked` rejects the mismatch. Use `six lock --target PLATFORM` to
replace the workspace lock for that graph.

The recipe name `bootstrap.lock` selects the host's pinned compiler. ARM64 and
RISC-V hosts use `bootstrap-aarch64.lock` and `bootstrap-riscv64.lock`; the
RISC-V one has no Roc. `six init` writes all three, so each host provisions its own
compiler. The executor hashes the actual compiler lock and task platforms
into each action key.

## A build can decide what to build next

After `bash prototype/run.sh`, try this from `prototype/`:

```sh
.out/six package --locked  # build the checked-in graph; run the printed welcome result
.out/six package --locked  # six cache hits, including both discovery actions
```

`config` produces the string `"hello"`. The C preprocessor reads that artifact
in [welcome](packages/welcome/main.c) and requests `hello` at `^1.0.0`.
The selected `hello` package runs its own scanner, which requests `world`.
Six builds the selected packages and links a program that prints `Hello, world!`.
Change `ARRIVING` to `0` in [config.c](packages/config/config.c) and run
`.out/six package` to get `Goodbye!` without building `hello` or `world`.
Restore `ARRIVING` to `1` to reuse the original graph.

- `six package` resolves from the workspace without reading or writing `six.lock`.
- `six lock` runs discovery and its prerequisites, then atomically replaces
  [six.lock](six.lock) with the reachable package IDs, directories and edges.
- `six package --locked` checks discovery against those pins. An added compatible
  release cannot displace a pin. A missing member, moved package or changed edge
  fails the build. Local source edits remain possible: the lock pins resolution,
  while action keys track file contents.
- `six fetch` fills the source cache from the locked graph, running discovery
  and its prerequisites to check the pins. It skips the final package build.
- `six package --frozen` enforces the same pins without network access. It
  fails on missing or corrupt sources, even if the built result is cached.

These commands work with `six serve` and share the action store and counters.
Package requests read manifests directly and leave the server's Roc generation alone.

### Workspace and package contracts

Run Six from the workspace root or any subdirectory. Six walks up to the
nearest `plan.roc` or `six.json` with a `root` requirement, stopping at a Git
or `.out` boundary. A member's `six.json` alone does not start a workspace, except at the
repository root: a package `six.json` beside `.git` is a workspace whose only
member is that package, recorded at path `.` in `six.lock`.
The server, store, lockfile and printed artifact paths all use the workspace
root, even when the command starts inside a member.

The workspace [six.json](six.json) lists member directories and a root requirement.
Each member has a [six.json](packages/welcome/six.json) with a unique `name@version`,
a `build` recipe and optional `dependencies`, `discover` and `downloads`. Names match
`[a-z][a-z0-9_-]{0,127}`. Versions are numeric `major.minor.patch` releases.
Each edge selects the highest matching release independently. An exact version pins
all three numbers. A caret allows compatible upgrades: `^1.2.3` stops before
`2.0.0`, `^0.2.3` before `0.3.0`, and `^0.0.3` matches only `0.0.3`.
Two consumers may use different releases. Direct dependencies need distinct names.

A manifest may also list `links`, symlinks such as
`{"path": "node_modules/zod", "target": ".pnpm/zod@3.24.1/node_modules/zod"}`.
A recipe source that names or contains a link's `path` creates it inside the
sandbox with its relative `target`; keys cover both strings, and the host never
follows them. `ignore` lists local directories that downloads and links stand
in for, such as a `node_modules` from a local install; Six leaves them out of
every source tree.

Recipes give a workspace-relative `toolchain` lock, `argv`, optional `env`
entries and package-relative `sources`, each a file or a directory. Six mounts
sources at their relative paths and direct dependencies at `deps/<name>`. `discover` sees declared
dependencies and writes `/tmp/out/deps.json`, an array such as
`[{"name":"world","version":"^0.2.0"}]`. Six sorts the requests by name,
resolves them recursively and rejects cycles. `build` sees both declared and
discovered dependencies and writes `/tmp/out/result`, a file or a directory
such as an install prefix, or the directory a recipe's `"output"` names. A
recipe with `"stdout": true` saves the tool's
standard output as that result, or as a scanner's `deps.json`, which suits
checks such as `tsc --noEmit` that write nothing else; a failing check prints
it. The root package can name more recipes under `tasks`, and
`six run NAME [--locked|--frozen]` runs one in place of `build`, after the
same dependencies. A passing check with unchanged inputs is a cache hit. JSON documents
are limited to 16 MiB and package paths through the graph to 256 levels.

Unlike the [evaluation-time Nix example](https://fzakaria.com/2026/12/12/poor-mans-dynamic-derivations),
discovery runs as a cached, network-isolated action. Its inputs can come from
the same build, even with an empty store. A scanner can select workspace packages;
it cannot supply commands, URLs or host paths. As each scanner finishes, Six
resolves its requests and schedules ready work without waiting for unrelated
scanners. Six appends tasks to the package graph in memory, leaving the Roc
plan snapshot alone. Each completed action wakes only the tasks waiting on it.
When the last input arrives, the task joins the ready queue. `lock` and `fetch`
run only scanners and the builds they need. The lockfile lists dependencies in
a stable order regardless of completion order.
Six does not emulate a deterministic VM.

### Pin remote source files in the package manifest

List each file under `downloads` and include its `path` in the `sources` of
each recipe that needs it, or a directory such as `node_modules` to include
every download beneath it. Downloads take precedence over local files at
those paths. Actions mount them in place, read-only, and their keys use the
verified hash and unpack settings instead of rehashing the bytes, so they
do not count toward the 64 MiB input limit. For example, this pins the Roc glue generator from `bootstrap.lock`:

```json
{
  "downloads": [{
    "path": "ZigGlue.roc",
    "url": "https://raw.githubusercontent.com/roc-lang/roc/0.1.0/src/glue/src/ZigGlue.roc",
    "sha256": "1863ef8ed10f4222f8ca4147fe8548c69cdb6618e380f7029df235704c1ca33b"
  }]
}
```

Pin each download with `sha256`, its lowercase hex digest, or with `integrity`,
npm's `sha512-<base64>` form as found in `package-lock.json` and
`pnpm-lock.yaml`. For reachable packages, the host fetches missing files with curl over HTTPS
and verifies their SHA-256 before publishing to `.out/sources/<sha256>`.
Six checks cached bytes on reuse and can build offline with a warm source
cache. `six lock` records the paths, URLs and hashes; `--locked` rejects
changes to those declarations before fetching them. Keep secrets out of URLs.
Six never executes downloads on the host.

### Build upstream source archives

Add `"unpack": "tar.gz"` to mount a verified archive's files as a directory at
`path`, and `"strip": N` to drop leading path components, like `tar
--strip-components`. After checking the archive's SHA-256, Six unpacks it
in-process into `.out/sources/<sha256>-<N>`. It creates only regular files and
directories with checked relative paths; links, special entries and paths
outside the stripped prefix fail the build. Unpacked files keep the owner's
execute bit.

[examples/lua](examples/lua) builds upstream Lua 5.4.7 from lua.org with a
`zig build` script, installs its library, headers and interpreter as one
directory result, and links an app against them:

```sh
cd prototype/examples/lua
six package --locked                          # prints Hello from Lua 5.4!
six package --locked --target windows-x86_64  # Lua and the app as Windows binaries
```

[examples/typescript](examples/typescript) type-checks and compiles a
TypeScript program with `tsc` from the `typescript` npm tarball, resolving `zod`
from a second tarball unpacked at `node_modules/zod`. Its
[`node.lock`](examples/typescript/node.lock) pins Node 22's musl build and the
Alpine musl, libgcc and libstdc++ packages it loads, plus busybox for
`/bin/sh`, for Linux x86-64 hosts.
A type error fails the action with `tsc`'s diagnostics:

```sh
cd prototype/examples/typescript
six package --locked   # compiles app/src to main.js in the printed result
```

### Resolve packages from a pinned registry

The workspace can point to one HTTPS index containing a JSON array of package
manifests. Set `registry.url` and `registry.sha256` in `six.json` alongside
`root` and the optional `members`. The hash covers the exact index bytes,
including recipes. A workspace can use a registry package as its root:

```json
{
  "root": {"name": "hello", "version": "^1.0.0"},
  "registry": {
    "url": "https://packages.example.org/index.json",
    "sha256": "<64 lowercase hex digits from a trusted copy of the index>"
  }
}
```

Run `six lock` to record the index and selected releases. On another machine
with the pinned toolchains installed, run `six fetch` before going offline,
then `six package --frozen`. Only reachable releases need source downloads.
To update the registry, review the index, update its hash and run `six lock`.

Registry packages must use `bootstrap.lock` or `toolchain.lock` and provide a
pinned download for every recipe source. Their downloads must use the index's
HTTPS origin. Six disallows redirects for the index and those files. Local
packages can depend on registry packages, but registry packages cannot request
local packages. A name shared by both sources is an error, even across versions.

## The seed builds a sandboxed copy of six

[`provision.sh`](provision.sh) verifies each download against a SHA-256 pin
before extraction. [`bootstrap.lock`](bootstrap.lock) supplies [Zig 0.17.1](https://github.com/roc-lang/roc/blob/0.1.0/build.zig.zon#L4),
Roc 0.1.0, its glue generator, and the platform's musl CRT
and libc. [`toolchain.lock`](toolchain.lock) supplies Rust, Cargo, the Rust
standard library, Alpine musl, libgcc and BusyBox, and the same Zig, which
compiles C. Each lock selects its own read-only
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
standard library. Scripts run without a network, and see only their package, the
outputs of the scripts they depend on, and `toolchain.lock`, which has a shell
but no CMake, Make, Perl or Python. If a script passes on the path of a file in
its own package, such as a header, the scripts after it see that package too.
Links in `OUT_DIR` become copies of what they name.

`Cargo.unit_graph` names the crate it refuses when a build uses link-time
optimization, a git dependency or another registry.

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

The digest is `Sha256` or `Sha512` in hexadecimal, or `Integrity` in npm's
`sha512-` form. It is the same download that package manifests declare, with the same cache in
`.out/sources` and the same unpacking rules. A cached file is checked again on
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

Six has no notion of a registry here. `Cargo.unit_graph` reads `Cargo.lock` with
`Build.read_source`, which is `Build.read` for a workspace file, and turns each
crates.io entry's name, version and checksum into a fetch. It mounts the crates
for Cargo in the layout `cargo vendor` writes, adding Cargo's checksum file with
`Build.text`. Git dependencies and other registries are refused.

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
`unwind`, which Rust's standard library needs. `Zig.roc` knows nothing about Rust.

### A plan can install and build a pnpm workspace

[`Pnpm.workspace`](platform/Pnpm.roc) runs the pnpm that `packageManager` pins.
Six downloads pnpm and each tarball in `pnpm-lock.yaml`, checks them against
their hashes, and serves them to `pnpm install --frozen-lockfile` inside the
sandbox, which has no network. pnpm itself lays out `node_modules`:

```roc
report = Pnpm.workspace({
	name: "//pnpm",
	group: "pnpm",
	root: "examples/pnpm",
	node: Build.ready("node.lock"),
	pins: "",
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
Pnpm.workspace({ ... }).with_origins(["https://npm.jsr.io", "https://codeload.github.com"])
```

A server must send the file itself, because Six follows no redirects. It sends no
credentials either, so private registries do not work. A `github:` dependency works,
as pnpm locks it to an archive.

If the lockfile says `type: git`, pnpm would clone the repository, as it does for
Codeberg or an `ssh` address. Six gives it the host's archive of that commit
instead, over `https`. GitHub, GitLab, Bitbucket, SourceHut and any Forgejo or
Gitea server have such archives, and need their origin in the plan. An archive
lacks the files that the repository marks `export-ignore`. It lacks submodules too,
so pnpm 11 and 12 refuse a package that has any. A package with a `prepare` script
needs the workspace's permission, as it does for pnpm itself, and the script has no
network to install `devDependencies` from.

The lockfile holds no hash for these packages. pnpm 9 and 10 record none for GitHub
archives either, and `packageManager` may lack pnpm's own. For all of them, name a
file such as `pnpm.pins` in `pins`, run `six pin pnpm.pins`, and
[commit it](#a-plan-can-pin-what-no-lockfile-hashes).

pnpm runs the install scripts of the packages that the workspace lists in
`onlyBuiltDependencies` or `allowBuilds`, and of no others, even if it sets
`dangerouslyAllowAllBuilds`. They have no network and no compiler. That is enough
for packages such as `esbuild`, `elm` and `lamdera`, whose scripts only link an
executable from a platform package that the lockfile pins. A script that downloads
a file fails. pnpm 9 also runs unlisted scripts, so Six runs none for it. The
workspace's own hooks, such as `prepare`, do not run during the install. Name
them in `scripts`, or call them with `Pnpm.run`.

pnpm 11 needs Node 22.13 or later. The x86-64 `node.lock` that Six carries is
older, so name a release with `Node.release` or `Node.file`. pnpm 12 is a native
executable, and Six takes its hash from the lockfile, where `pnpm install`
records it. Packages always go in `node_modules`, even if the project sets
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
}).and_then(|workspace| Pub.run(workspace, {
	name: "//hello:compile",
	group: "hello",
	directory: "",
	argv: ["dart", "compile", "exe", "bin/main.dart", "-o", "hello"],
	sources: ["bin"],
	inputs: [],
	outputs: ["hello"],
}))

plan = [Build.target({ name: "//compile", group: "runtime", outputs: ["files"] }, hello)]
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

### A plan can use Six packages, from here or another project

[`Package.resolve`](platform/Package.roc) reads the [package
descriptions](#workspace-and-package-contracts) in `six.json` files, chooses a
release of each package, and builds them as cached actions. This plan takes one
package from its own repository, whose dependencies come from another Six project:

```roc
resolved = Package.resolve({
	name: "//packages",
	sources: [
		Local(""),
		Project({ namespace: "acme/tools", url: "https://codeload.github.com/acme/tools/tar.gz/COMMIT", directory: "" }),
	],
	needs: [Package.require("app", "^1.0.0"), Package.require("acme/tools/parser", "^2.1.0")],
	pins: "six.pins",
	target: "x86_64-linux-musl",
})

plan = [Build.target({ name: "//app", group: "runtime", outputs: ["result"] }, resolved.and_then(|all| Package.build(all, "app")))]
```

`six build packages` does this for the [packages](packages) of this checkout.

The plan gives each project a namespace, and a project's packages find each other
there by their plain names. A `hello` in another project therefore never stands in
for a local `hello`. A local `six.json` names a package from elsewhere in full, as in
`"acme/tools/parser"`, and finds it at `deps/acme/tools/parser`. A package
cannot bring in a project that the plan does not list.

The library keeps four things apart:

- A requirement says which versions would do: `1.2.3` or `^1.2.3`.
- A package URL says which release was chosen, such as
  `pkg:six/acme/tools/parser@2.1.4`. `releases` lists them. Six defines this
  type, which the package URL standard does not have yet.
- A source says where files come from. `six pin six.pins` records the SHA-256 of each
  archive and index.
- An action's key says whether a result can be reused. It covers the package's own
  files and not the archive that they came in, so a new commit rebuilds only the
  packages that it changed.

The choice depends only on the plan and on pinned or local files, so there is no
lockfile. Changing a commit in the plan is how to update.

[`PubGrub.solve`](platform/PubGrub.roc) makes the choice. Unlike `six package`, it
picks one release of each package for the whole plan, the newest that fit together.
If none do, it says why:

```text
Because b needs c ^2.0.0 and a needs c ^1.0.0, b and a cannot be used together.
Because the plan needs a ^1.0.0, b and the plan cannot be used together.
Because the plan needs b ^1.0.0, the plan's requirements cannot be met.
```

A `discover` recipe can find more requirements. Six builds what the recipe needs, runs
it, and chooses again, until nothing is left to discover. Only then do the other
packages build, since a later discovery could change which release they use. A chain
of packages in which each is discovered by the last can be about 60 long.

A package from another project must use a toolchain that Six carries, because Six
installs toolchains outside the sandbox. Its `downloads` need `with_origins`. An
`Index` source is a JSON list of descriptions, like a [pinned
registry](#resolve-packages-from-a-pinned-registry). `links` and `tasks` work only
with the `six package` and `six run` commands, which also remain the way to build
packages natively on ARM64 Windows and on RISC-V, where Roc does not run.

### A plan can pin what no lockfile hashes

An `elm.json` names exact versions without hashes. `six pin FILE [GROUP]` builds
the group, and adds to FILE the SHA-256 of each download that it lacks, trusting
what the URL serves that once. Commit the file. `six build` refuses a download
without a hash there, and neither command replaces one. To trust a URL again,
delete its line. A library asks for this with
[`Build.pinned`](platform/Build.roc), and the plan's origins still limit where it
may download from.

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
Six writes to `.out`, and a lock of the same name in the repository wins:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }
```

A task's `toolchain` can also be the text of a lock, which is what
[`Node.release`](platform/Node.roc) returns for any task that needs Node.

The same plan runs on ARM64 Linux, where `NAME.lock` means its ARM64 sibling
`NAME-aarch64.lock`. Six carries siblings for `bootstrap.lock`, `node.lock` and
`node-glibc.lock`. A repository with its own lock needs its own sibling, or the
build fails there. Install `six` on ARM64 with `bash prototype/run.sh install`.
`Pnpm` plans work on both CPUs from one `pnpm-lock.yaml`.

The custom [`platform/main.roc`](platform/main.roc) requires
`List(Build(Build.Built))` and hands it to the Zig host through a structured hosted
function. [`host.zig`](host.zig) uses generated ABI layouts, copies values into
Zig-owned storage, and recursively releases the transferred Roc values. Its
Roc allocator checks for leaks on every configuration.

## The executor owns the configurer

Following the configurer/maker split from the
[June 30 Zig devlog](https://ziglang.org/devlog/2026/#2026-06-30), every build
goes through the [executor](executor.zig). It verifies the installed link inputs,
runs the pinned `roc build` on `plan.roc`, then runs `.out/six-configure .out/plan.json`.
The configurer writes the host's Zig-owned copies of the plan to that file, copied
before the Roc values are released; the Roc app never encodes anything, and the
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
determine which actions run. Six runs one action per available CPU, up to
eight by default. Set `SIX_JOBS` to a number from 1 through 256 to override
that limit. For a persistent executor, set it when starting `six serve` and
check the limit with `six status`. Each action has separate input snapshots
and logs. The executor prints each log on completion
and serializes publication. After a failure it drains active workers without
starting more actions. For each action, bubblewrap mounts the pinned toolchain tree
read-only as the root, mounts only declared source files and dependency outputs
under `/tmp/work`, disables network access, clears the ambient environment, and
runs the declared command. On a miss the executor mounts private, writable
copies of the bytes it hashed, so tools may write beside their sources, and
gives the action fresh output space. It copies named outputs to
`.out/store/.pending`, syncs the files, directories and receipt, then publishes
the whole directory by rename to `.out/store/<input-key>` and syncs the store.
A failed collection publishes nothing. The next publication clears abandoned staging.

The key includes the task/action specification, toolchain lockfile, a versioned
execution policy, and framed bytes of each source or dependency artifact. A
consumer hashes the **artifact bytes it uses**, not its producer's action key
or unrelated graph nodes. Artifact inputs must name outputs of explicit
prerequisites. No live host `/usr` is mounted. Both `test` and `docs` run a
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
inputs put at the same path. Prefer these helpers to writing `Source`, `Artifact`
and `Output` records, which must state every field: `exclude`, `overlay`, and
`tree`.

Outputs must not contain symlinks, except in `Build.tree`. It keeps an output
directory as the tool wrote it, including relative links. Later actions key
on the tree's digest and mount its entries read-only in place, so it does not
count toward the 64 MiB limit. They can add entries beside them, such as
`node_modules/.cache`. Six does not hash a stored tree again on later builds.

## Trust and limits

The action is isolated from the host filesystem, but that does not promise
bit-for-bit reproducible output: kernel behavior, CPU, clock, randomness, and
non-deterministic tools still matter. Six trusts the checkout, local action store
and unpacked toolchains; checked archive digests do not mean the assembled tree is re-audited
on every run. Host tools run the trusted installer scripts during provisioning,
including when a build assembles a toolchain lock from a cloned workspace;
build and discovery actions are filesystem- and network-isolated. There is no
registry publishing, scoped lockfile, remote execution, OS activation, or CI
emitter. Sandboxing requires Linux and bubblewrap.

Keep `.out` private. The advisory lock covers cooperating executors in one
workspace. Do not share the store across workspaces or use this server as a
multi-user service. The [GitHub Actions workflow](../.github/workflows/ci.yml)
runs `bash prototype/check.sh` on GitHub; an Amp-only remote needs a separate
CI runner to invoke the same command.
