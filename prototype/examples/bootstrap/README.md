# A C compiler from a seed of 181 bytes

This plan builds the start of a full-source bootstrap, as [Guix](https://guix.gnu.org/en/blog/2023/the-full-source-bootstrap-building-from-source-all-the-way-down/)
and [live-bootstrap](https://github.com/fosslinux/live-bootstrap) do: from `hex0-seed`,
a program of 181 bytes that a person can check against its commented source, to a
TinyCC that GNU Mes compiled. Every step is a sandboxed action that sees the
pinned sources and the results of earlier steps, and nothing else. No action has a
toolchain: [`Build.no_toolchain`](../../platform/Build.roc) leaves the sandbox empty
but for the inputs.

```sh
six build stage0   # the stage0-posix tools, in 15 seconds
six build mes      # GNU Mes and its C library, in 5 minutes more
six build tcc      # tcc-mes, in 5 more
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

[Stage0.roc](Stage0.roc) has each command of stage0-posix's three kaem scripts as one
action, 80 in all. Six does what `kaem-0` and `kaem` do there, which is to run the
commands in order. [Mes.roc](Mes.roc) and [Tcc.roc](Tcc.roc) follow live-bootstrap's
`steps/mes-0.28/pass1.kaem` and the start of `steps/tcc-0.9.26/pass1.kaem`.

## What the results are checked against

The plan uses the versions that live-bootstrap pins: stage0-posix 1.9.1, Mes 0.28,
nyacc 1.00.2 and a TinyCC 0.9.26 that MesCC can compile. Guix pins stage0-posix 1.6.0,
Mes 0.25.1 and a later commit of the same TinyCC. It records the hashes of the
sources, while stage0-posix and live-bootstrap also publish the hash of each program
that a stage makes, which is what a port can be held to.

- `stage0` runs the bootstrapped `sha256sum` on stage0-posix's `x86.answers`, as its
  own script does. All 19 tools match.
- `mes` compares 13 files with live-bootstrap's `mes-0.28.x86.checksums`: `mes-m2`,
  `mescc.scm`, and the libraries and their assembly. All match.
- `tcc` compares `simple-patch` and `tcc-mes` with live-bootstrap's checksums, and
  runs `tcc-mes -version`.
- The archives of Mes, nyacc and TinyCC have the SHA-256 that live-bootstrap's
  `sources` files name. [six.lock](six.lock) has the hashes of the others, which Six
  recorded. Those are the repositories of stage0-posix 1.9.1 at the commits of its
  submodules, and five files of live-bootstrap.

## Where Six stood in the way

Six's core has one change for this plan: a toolchain lock can be an empty line, which
`Build.no_toolchain` is. The rest are limits that the plan works around, or stops at.

- **A toolchain is only ever a lock's archives.** No action can use what an earlier one
  built as its root, or mount an input outside `/tmp/work`. live-bootstrap installs
  to `/usr`, and `tcc-mes` has `/usr/lib/mes` and `/usr/include/mes` compiled in, so
  here it finds neither its C library nor its headers. The plan stops there. The next
  steps, `tcc-boot0` to `tcc-boot2`, need Mes's files at those paths.
- **Another project's package cannot use `Build.no_toolchain`.** Six holds those to the
  toolchains that it carries, so this plan is not yet a package that others can use.
- **`Build.fetch` follows no redirect and takes one URL.** GitHub serves a release's
  files through one, so the plan cannot fetch the `stage0-posix-1.9.1.tar.gz` that a
  hash from Guix or GitHub would pin, or nyacc from its release. It fetches each
  submodule from `codeload.github.com` instead, and nyacc from a mirror. Guix lists
  several mirrors for each source.
- **Six unpacks `.tar.gz` only, and no link to a directory.** live-bootstrap's own
  archive has such links, so the plan fetches the five files that it needs one by one.
  TinyCC 0.9.27 comes as `.tar.bz2`. A link to a file becomes a copy, which is what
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
  the kaem scripts, with each file that a command reads as an input.
- **Six does not know which CPU an action's program is for.** The plan builds x86
  programs on every host, and works only where the kernel runs them.

What needed nothing: the seed runs as an input like any other file, its execute bit
comes from the archive, and Six gives every output the same mode, though `hex0` makes
its files private.
