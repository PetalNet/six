# A C compiler from a seed of 181 bytes

This plan builds the start of a full-source bootstrap, as [Guix](https://guix.gnu.org/en/blog/2023/the-full-source-bootstrap-building-from-source-all-the-way-down/)
and [live-bootstrap](https://github.com/fosslinux/live-bootstrap) do: from `hex0-seed`,
a program of 181 bytes that a person can check against its commented source, to the
TinyCC 0.9.27 that its project released, and a GNU Make that it compiles. Every step
is a sandboxed action that sees the pinned sources and the results of earlier steps,
and nothing else. No action has a toolchain. [`Build.no_toolchain`](../../platform/Build.roc)
leaves the sandbox empty but for the inputs in `/tmp/work`, and `Build.inputs_as_root`
makes the inputs the whole root, for the compilers that look for their files in `/usr`.

```sh
six build stage0       # the stage0-posix tools, in 15 seconds
six build mes          # GNU Mes and its C library, in 5 minutes more
six build tcc          # tcc-mes in 5 more, then three rounds of TinyCC in seconds
six build tcc-0.9.27   # the released TinyCC, and a program that it compiles
six build make         # GNU Make 3.82, in half a minute
```

The programs are for 32-bit x86, which Guix also bootstraps x86-64 from. They run on an
x86-64 Linux whose kernel runs 32-bit programs.

## The stages

Each group of the plan is a stage, and `six` lists them.

| Stage | Built by | Makes |
| --- | --- | --- |
| `hex0` | `hex0-seed` | the seed again, from its source in hexadecimal |
| `kaem-0` | `hex0` | a minimal shell, which stage0-posix runs its scripts with |
| `hex1` | `hex0` | hexadecimal with one-letter labels |
| `hex2-0` | `hex1` | a linker with long labels |
| `catm` | `hex2-0` | a program that joins files |
| `M0` | `hex2-0`, `catm` | a macro assembler |
| `cc_x86` | `M0` | a compiler for a subset of C, in assembly |
| `M2` | `cc_x86` | M2-Planet, a C compiler in that subset |
| `blood-elf-0` | `M2` | a program that writes debug sections |
| `M1-0`, `hex2-1` | `M2` | the macro assembler and the linker, in C |
| `M1`, `hex2`, `kaem` | `M2`, `M1-0`, `hex2-1` | the same, with M2libc's full C library |
| `M2-Mesoplanet`, `blood-elf`, `get_machine`, `M2-Planet` | `M2`, `M1`, `hex2` | the released tools |
| `mescc-tools-extra` | `M2-Mesoplanet` | `sha256sum`, `untar`, `ungz`, `cp` and nine more |
| `stage0` | `sha256sum` | the check of 19 tools against `x86.answers` |
| `mes` | `M2-Planet`, then `mes-m2` | the Scheme interpreter `mes-m2`, nyacc's parser tables, and Mes's C library, which MesCC compiles |
| `tcc` | MesCC | `tcc-mes`, TinyCC 0.9.26 as MesCC compiles it |
| `tcc` | `tcc-mes` | Mes's C library again, and `tcc-boot0`, TinyCC as it compiles itself |
| `tcc` | `tcc-boot0`, then `tcc-boot1` | the same twice more: `tcc-boot1`, and `tcc-boot2`, which is `/usr/bin/tcc` |
| `tcc-0.9.27` | `tcc-boot2` | TinyCC 0.9.27, and Mes's C library as it compiles it |
| `make` | TinyCC 0.9.27 | GNU Make 3.82 |

[Stage0.roc](Stage0.roc) has each command of stage0-posix's three kaem scripts as one
action, 80 in all. Six does what `kaem-0` and `kaem` do there, which is to run the
commands in order. [Mes.roc](Mes.roc), [Tcc.roc](Tcc.roc) and [Make.roc](Make.roc)
follow the `pass1.kaem` of live-bootstrap's steps `mes-0.28`, `tcc-0.9.26`,
`tcc-0.9.27` and `make-3.82`. Its next steps are `patch-2.5.9` and `gzip-1.2.4`,
which TinyCC compiles as it does Make.

## What the results are checked against

The plan uses the versions that live-bootstrap pins: stage0-posix 1.9.1, Mes 0.28,
nyacc 1.00.2, a TinyCC 0.9.26 that MesCC can compile, TinyCC 0.9.27 and Make 3.82. Guix pins stage0-posix 1.6.0,
Mes 0.25.1 and a later commit of the same TinyCC. It records the hashes of the
sources, while stage0-posix and live-bootstrap also publish the hash of each program
that a stage makes, which is what a port can be held to.

- `stage0` runs the bootstrapped `sha256sum` on stage0-posix's `x86.answers`, as its
  own script does. All 19 tools match.
- `mes` compares 13 files with live-bootstrap's `mes-0.28.x86.checksums`: `mes-m2`,
  `mescc.scm`, and the libraries and their assembly. All match.
- `tcc` compares 11 files with live-bootstrap's `tcc-0.9.26.x86.checksums`:
  `simple-patch`, `tcc-mes`, `tcc-boot0`, `tcc-boot1`, `tcc`, and the C library, its
  start files and `libtcc1.a` as `tcc-boot2` compiles them. All match. It then runs
  `tcc -version`.
- `tcc-0.9.27` compares `tcc` with live-bootstrap's hash, which matches. That `tcc`
  then compiles a C program that prints a line, and the action runs it.
- `make` compares `make` with live-bootstrap's hash, which matches, and runs
  `make --version`.
- The archives of Mes, nyacc, both TinyCCs and Make have the SHA-256 that
  live-bootstrap's `sources` files name. [six.lock](six.lock) has the hashes of the
  others, which Six recorded. Those are the repositories of stage0-posix 1.9.1 at the
  commits of its submodules, and 13 files of live-bootstrap.

## Where Six stood in the way

Six's core has two changes for this plan, both locks that pin nothing.

- **`Build.no_toolchain` is a lock of one empty line.** Its actions see their inputs in
  `/tmp/work` and nothing else. The stages up to `tcc-mes` use it.
- **`Build.inputs_as_root` makes the inputs the root of the sandbox.** A toolchain was
  only ever a lock's archives, and an input was only ever under `/tmp/work`.
  live-bootstrap installs to `/usr`, and every TinyCC here has `/usr/lib/mes` and
  `/usr/include/mes` compiled in, so under `/tmp/work` it finds neither its C library
  nor its headers. With this lock, the input `usr/lib/mes/libc.a` is the file
  `/usr/lib/mes/libc.a`, and the action starts in `/`. TinyCC also records the
  directory that it compiles in, so the plan puts the sources where live-bootstrap
  unpacks them, such as `/steps/tcc-0.9.26/build`. Without that, the hashes differ.

The rest are limits that the plan works around.

- **Inputs as the root do not work on Windows,** where Six runs actions in WSL and
  its script there binds a toolchain as the root. The build fails with
  `UnsupportedPlatform`.
- **An earlier result is not a toolchain.** Each action of `Tcc.roc` lists the
  compiler, the headers and the libraries that it needs as inputs. A lock cannot
  name the output of a task, so no later plan can say `toolchain: tcc` and have the
  files of this bootstrap.
- **Another project's package cannot use either lock.** Six holds those to the
  toolchains that it carries, so this plan is not yet a package that others can use.
- **`Build.fetch` follows no redirect and takes one URL.** GitHub serves a release's
  files through one, so the plan cannot fetch the `stage0-posix-1.9.1.tar.gz` that a
  hash from Guix or GitHub would pin, or nyacc from its release. It fetches each
  submodule from `codeload.github.com` instead, and nyacc from a mirror. Guix lists
  several mirrors for each source.
- **Six unpacks `.tar.gz` only, and no link to a directory.** live-bootstrap's own
  archive has such links, so the plan fetches the 13 files that it needs one by one.
  TinyCC 0.9.27 and Make come as `.tar.bz2`, which `Build.fetch` takes as one file.
  `Stage0.unpack` is an action that unpacks it with the bootstrapped `unbz2` and
  `untar`, as live-bootstrap does. A link to a file becomes a copy, which is what
  live-bootstrap makes of Mes's two by hand.
- **An output is a file in `/tmp/out`, or a directory under the inputs.** MesCC names
  the strings of a program after the file that it writes, as the command line has it.
  To get `_string_libc.s_0` and not `_string_/tmp/out/libc.s_0`, it has to write to
  its own directory. So `Mes.mescc` starts it in an output directory, with `RunIn`,
  and every other path goes through `..`.
- **An artifact input has no `exclude`.** live-bootstrap deletes two generated files
  of Mes before it builds. Here they stay, and nothing reads them. nyacc's generated
  tables are a whole directory, which an output directory can hide.
- **A plan names every command.** The 80 actions of `Stage0.roc` are a transcript of
  the kaem scripts, with each file that a command reads as an input. Make's 27 C
  files are 27 actions, which Six runs side by side.
- **`result` has one file for each name.** The stages check themselves with tasks
  whose output is `checked`, and several compilers write a `libc.a`. Six leaves
  those out of `result` and says so. They are in its store.
- **Six does not know which CPU an action's program is for.** The plan builds x86
  programs on every host, and works only where the kernel runs them.

What needed nothing: the seed runs as an input like any other file, its execute bit
comes from the archive, and Six gives every output the same mode, though `hex0` makes
its files private.
