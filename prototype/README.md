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

### Adopt a pnpm project

In a repository with `package.json` and a pnpm 9 or 10 `pnpm-lock.yaml`:

```sh
six import pnpm        # writes six.json, node.lock and .gitignore
six lock               # fetches and verifies every tarball
six package --locked   # runs the build script
six run lint --locked  # runs any other package.json script
```

The import sets `"pnpm": "pnpm-lock.yaml"` in the root package's `six.json`.
Whenever Six loads that package, it reads the lockfile and turns each locked
package into a download pinned by its npm `integrity`, unpacked at
`node_modules/.pnpm/<id>/node_modules/<name>` as pnpm would, and each
dependency edge into a link. The sandbox creates those symlinks, so Node
resolves every package's dependencies from its real path, exactly as with
pnpm's isolated layout. Each importer's `node_modules/.bin` holds a shim for
every executable its direct dependencies declare in `package.json`. Each
store entry's `node_modules/.bin` holds the executables of its dependencies
other than `link:` ones, and its own when it is a `file:` directory or when
`packageManager` pins pnpm 12 or later or pins nothing. As with
pnpm, the shim runs the target through the interpreter its `#!` line names,
or `node` for JavaScript without one, so the target needs no execute bit.
Hoisting follows `hoist`, `hoistPattern`, `publicHoistPattern`,
`shamefullyHoist` and `hoistWorkspacePackages` from `pnpm-workspace.yaml` or
`.npmrc`, linking packages into `node_modules/.pnpm/node_modules` or the root
`node_modules` in pnpm's order. Six refuses a `nodeLinker` other than
`isolated` and a custom `virtualStoreDir`.
Optional
packages for other platforms are dropped; actions run on Linux x86-64 with
the C library of the Node build `node.lock` pins, musl by default.

Some native packages, such as `@duckdb/node-api` 1.x, publish only glibc
builds, which fail to load on musl with "Error loading shared library
ld-linux-x86-64.so.2". `six import pnpm --glibc` writes `node.lock` from
`node-glibc.lock` instead: the official Node build with glibc, libgcc and
libstdc++ from pinned Arch Linux packages, and busybox, so no host library
reaches the sandbox. Optional packages then follow glibc, and every action
keys apart from its musl counterpart. An existing `node.lock` decides the C
library; remove it to switch.

On an ARM64 Linux host, or ARM64 WSL2, actions run ARM64 Node from
`node-aarch64.lock`, which the import writes beside `node.lock` for the same
C library. It copies Six's `node-aarch64.lock` (Node 22.21.1, the first musl
build of Node 22 for ARM64) or `node-glibc-aarch64.lock` (Node 22.12.0 with
glibc 2.36, libgcc and libstdc++ from pinned Debian 12 packages). Any toolchain lock
`NAME.lock` has an ARM64 sibling `NAME-aarch64.lock`, and an x86-64 Node lock
without one fails on ARM64. The layout then
picks ARM64 native packages, and `six lock` records them in `six.lock` beside
the x86-64 downloads when they differ, so one `six.lock` serves both hosts and
x86-64 keys stay as they were. A `six.lock` without ARM64 entries needs
`six lock` once before an ARM64 host can use it. The lockfile stays the source of truth: after `pnpm add` or
`pnpm update`, run `six lock`, and `--locked` rejects a lockfile that changed
since.

Without a `six.json`, the import starts a root package from `package.json`.
The `build` script becomes the build recipe, and its `dist` directory becomes
the result. Every other script becomes a task whose result is its standard
output. Scripts run with busybox `sh`, `node_modules/.bin` on `PATH`, and every
top-level entry as a source except `.git`, `dist`, names `.gitignore` lists,
and Six's own files. When
`.nvmrc` or `.node-version` names an exact version, `node.lock` pins that Node
release from `unofficial-builds.nodejs.org`, or `nodejs.org` with `--glibc`,
by its published SHA-256.

A recipe's `"output"` names a directory, such as `dist`, that the tool writes
in place of copying it from the sources. Six publishes it as the result and
never touches the checkout's copy.

When `packageManager` pins pnpm with a hash, as in
`"pnpm@10.27.0+sha512.<hex>"`, that pnpm tarball is mounted and linked into
`node_modules/.bin`, so tools such as turbo can run member scripts through it.
The import sets `pnpm_config_verify_deps_before_run=false`, because Six
installs `node_modules` and pnpm must not reinstall it.

In a pnpm workspace, the import lays out every importer's `node_modules`, links
`workspace:` dependencies to the other member's directory, and lists those
`node_modules` directories under `ignore` so a local install never leaks in.

Each workspace member with a `build` script also becomes its own cached
package, named after its npm name, such as `eslint-deputy-config` for
`@eslint-deputy/config`. Its action runs in the member's directory: first
the same-package scripts that `turbo.json`'s `build` task depends on, such as
`typegen`, then `build`. Its `dist` is the result. Its sources are the
workspace's top-level files, the dependency store and the directories of the
members it reaches through `workspace:` links. Each built member among them
is a dependency whose result mounts at that member's `dist`. The root package
depends on every built member, so `six package` and every `six run` task see
each `dist` in place, never the checkout's. Editing one member rebuilds it and
the members downstream of it; the rest stay cached.

A member also publishes what those earlier scripts write elsewhere in its
directory, and every action that sees the member's directory gets those files
in place. When `turbo.json` lists `outputs` for such a task, as in
`"typegen": {"outputs": ["src/typegen.d.ts"]}`, those paths are published;
they must stay inside the member and not name `dist` or `node_modules`.
Without `outputs`, the member publishes the `.d.ts` files the action creates
or changes, outside `dist` and `node_modules`. Checkout copies never become
inputs: not declared outputs, not a built member's `dist`, and not `.d.ts`
files in any member that `.gitignore` covers. A stale checkout therefore
shares cache entries with a clean clone.

Two repositories show the result from a fresh clone, with no edits after
`six import pnpm`:

- `lishaduck/tsdown-js-dts-repro`: the build fails on the same ATTW
  resolution error that native `tsdown` reports, which is the bug the
  repository reproduces. With `tsdown --no-attw`, `dist` matches the native
  build byte for byte, using Rolldown's native musl binding from its tarball.
- `lishaduck/deputy`: 20 importers become 561 tarballs and 1,194 links, and
  13 members become cached packages, on Node 25.2.1 from `.nvmrc`.
  `six run typecheck` builds them in dependency order, then runs `tsc -b`
  against their `dist` and generated `src/typegen.d.ts` with no errors.
  Editing `define-config` rebuilds it and its 11 dependents while `typegen`
  stays cached, and editing `html` rebuilds only `html`. With a stale `dist`
  and `typegen.d.ts` in every member, every action is a cache hit.
  `six run prepare` still runs `turbo run typegen build` in one action, and
  all 24 turbo tasks succeed.

The import never runs install scripts. Tarballs come from `registry.npmjs.org`
unless the lockfile records a `tarball` URL.

Local dependencies resolve as pnpm resolves them, at any depth. A `link:`
dependency is a symlink to its directory. A `file:` directory is copied into
the store with the files pnpm packs: `files`, else `.npmignore` or
`.gitignore`, with negations, `**`, classes, braces, brace ranges such as
`{1..3}`, extended globs such as `@(a|b)` and `!(x)`, and the ignore files of
nested directories. pnpm 10 picks them as npm-packlist 5.1.3 does and drops
every symlink. pnpm 11 uses npm-packlist 10's rules, which differ in how
anchored patterns reach directories and how `files` negations apply, and keep
each symlink that resolves to a file inside the directory, as a relative link.
pnpm 12 ports those rules, but its globs also match an empty path segment, so
`src/!(x)` leaves out all of `src`. Six follows the pnpm that `packageManager`
pins, or pnpm 12 without a pin. Like pnpm in a fresh checkout,
`bundleDependencies` adds nothing when the directory has no `node_modules`;
Six refuses bundled packages a local install put there. A `file:` tarball is pinned
by the lockfile's integrity like a download, and Six fails with "run pnpm
install" once the file no longer matches. Each workspace member's action sees
only the local directories its dependencies reach, so editing one rebuilds the
members that use it. Paths outside the workspace are refused.

`pnpm patch` output applies as pnpm applies it. Six reads each patched
release's hash from `patchedDependencies` and its file from the lockfile
(pnpm 9), `pnpm-workspace.yaml`, or `package.json`'s `pnpm` field, checks the
file's SHA-256 against the lockfile, and applies the git-style diff to the
unpacked tarball before any action sees it. The patched tree has its own cache
entry. A patch edited since `pnpm install` fails with `PatchChecksumMismatch`,
and one that no longer applies fails with `PatchDoesNotApply`; Six refuses
rename, copy and binary patches.

`six add NAME@VERSION` adds a direct dependency to the local workspace root
package. The release must be available in the workspace or its pinned registry.
For example, in `prototype/`, `six add world@^0.2.0` makes `world` available
to `welcome` directly. Six resolves and runs discovery before writing the
manifest and refreshing the entire lockfile. `six update` refreshes the same
graph without editing the manifest, just like `six lock`. Neither command
changes the registry digest.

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

## Run the package CLI on Windows with WSL2

`six.exe` manages the workspace, lockfile and cache on Windows. It uses
Windows system curl for downloads. On a cache miss it runs the scanner or
compiler inside bubblewrap in the default WSL2 distribution. There is no
unsandboxed fallback. A root recipe with a `{target}` argument builds for
Windows by default. A recipe without one, such as a Node build, produces the
same Linux output as on Linux and shares its cache entries. Roc plans and the
server require Linux.

A Windows drive records no execute bits, and WSL may report its files as
0644, so Six marks files executable inside the sandbox itself: its
`node_modules/.bin` shims; entries an npm tarball packs with the execute bit,
such as turbo's native binary; and copied files git tracks as executable,
such as `./scripts/typegen.ts`. Six reads those modes from `.git/index`
directly, so it needs no Git installation, and the same commit keys the same
actions as on Linux. Outside a Git checkout, or for untracked files, a file is
executable when it starts with `#!`. Six
passes bwrap's options through a file, since a pnpm layout's mounts exceed
Windows' 32,767-character command line, and removes each action's input
copies from inside WSL, so Windows never handles the Linux symlinks bwrap
leaves there. A layout's links and `.bin` shims reach the sandbox as one
directory rather than one bwrap option each, since bwrap accepts at most 9000
arguments; on Windows, WSL unpacks them from a tar into its own `/tmp`.

Use a local drive accessible to WSL2. In the default distribution, install
the Linux prerequisites above and enable unprivileged user namespaces for
`/usr/bin/bwrap`. `six.exe` assembles missing toolchains in the WSL user's
cache, as on Linux. To build `six.exe`, run this from `prototype/` on that drive:

```sh
bash provision.sh --cache
tools="${XDG_CACHE_HOME:-$HOME/.cache}/six/.out/toolchains/$(sha256sum bootstrap.lock | cut -d ' ' -f 1)/root"
mkdir -p .out
"$tools/zig" build-exe executor.zig -target x86_64-windows-gnu -O ReleaseSafe -fstrip -femit-bin=.out/six.exe
```

For ARM64 Windows with ARM64 WSL2, use `bootstrap-aarch64.lock` and
`aarch64-windows-gnu`. From PowerShell in `prototype/`, run:

```powershell
.\check-windows.cmd
.\.out\six.exe package --locked
.\.out\six.exe package --frozen
```

The check creates a temporary workspace, builds from its member directory,
checks the cache hit and runs the executable. The package commands build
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
environment Cargo would give it, and reads the `cargo:` lines it prints before
it chooses the `rustc` command. `OUT_DIR` has the same path in every action
that uses it. If an edited script prints and writes the same as before, the
crates after it stay cached. A crate that both the binary and a macro use, with
different settings, is built once for each, as `//cargo:NAME` and
`//cargo:host:NAME`.

Scripts run without a network, and see only their package, the outputs of the
scripts they depend on, and the Rust toolchain, which has no C compiler.
`Cargo.unit_graph` names the crate it refuses when a build uses link-time
optimization, a git dependency or another registry.

A function cannot leave the program that defines it, so each choice becomes an
ordinary action that runs the configurer itself in the sandbox, as
`six-configure --expand NAME...`, with the data mounted as inputs. It replays
only the choices that lead to NAME and writes the chosen graph as `graph.json`.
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

Rust's standard library calls names such as `open64`, which the newer musl in
Zig no longer offers. `Cargo.large_file_names` supplies them as an assembly
file, so a Zig program that links Rust compiles that file and names the system
libraries `c` and `unwind`. `Zig.roc` knows nothing about Rust.

### A plan can install and build a pnpm workspace

[`Pnpm.workspace`](platform/Pnpm.roc) runs the pnpm that `packageManager` pins.
Six downloads pnpm and each tarball in `pnpm-lock.yaml`, checks them against
their hashes, and serves them to `pnpm install --frozen-lockfile
--ignore-scripts` inside the sandbox, which has no network. pnpm itself lays out
`node_modules`:

```roc
report = Pnpm.workspace({
	name: "//pnpm",
	group: "pnpm",
	root: "examples/pnpm",
	node: "node.lock",
	integrity: "",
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
	sources: [],
	outputs: [],
}))
```

`six build pnpm` builds [examples/pnpm](examples/pnpm). Each member's `scripts`
run as one cached action, after those of the members it links. An action sees
only its own member and the ones that it reaches, with their built `outputs`.
A checkout's `node_modules` and built files never reach it. `Pnpm.run` runs any
other command the same way, and a command in the root sees every member.

The `sources` of a workspace are visible to all scripts, so changing one reruns
them all. Give a file that one command reads to that command instead.

It needs a version 9 lockfile, and pnpm 9 or 10 pinned in `packageManager`. If
the pin has no hash, pass pnpm's npm integrity as `integrity`. Packages come from
npm's registry or from the workspace. Git dependencies and other registries are
refused. Install scripts do not run.

Six gives pnpm the directories and tarballs that `file:` and `link:` dependencies
name, and pnpm packs or checks them itself. Editing one repeats the install, and
then the scripts whose packages changed. A script also sees the directories that
its member reaches through `link:`. Paths outside the workspace are refused.
pnpm leaves symlinks out of the `file:` directories that it packs. List patch
files in `config`.

### Any repository can have a plan

`six` carries its Roc platform and the locks `bootstrap.lock`, `toolchain.lock`,
`node.lock` and `node-glibc.lock`. A `plan.roc` elsewhere names the platform that
Six writes to `.out`, and a lock of the same name in the repository wins:

```roc
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }
```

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
workspace and artifact input per action. Keys cover each file's relative path, bytes and owner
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
