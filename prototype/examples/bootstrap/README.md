# A C++ compiler and a shell from a seed of 181 bytes

This plan builds a full-source bootstrap, as [Guix](https://guix.gnu.org/en/blog/2023/the-full-source-bootstrap-building-from-source-all-the-way-down/)
and [live-bootstrap](https://github.com/fosslinux/live-bootstrap) do: from `hex0-seed`,
a program of 181 bytes that a person can check against its commented source, to
GCC 10.5.0 and its C++ library. On the way are GNU Mes, TinyCC, GCC 4.0.4 and
4.7.4, 17 versions of Perl and 8 of Python. That is build 158 of the 170 in
live-bootstrap's manifest. The last action compiles [Oils](https://oils.pub), a shell
in C++, with that compiler. Every step is a sandboxed action that sees the pinned
sources and the results of earlier steps, and nothing else. No action has a toolchain.
[`Build.no_toolchain`](../../platform/Build.roc) leaves the sandbox empty but for the
inputs in `/tmp/work`, and `Build.inputs_as_root` makes the inputs the whole root, for
the compilers that look for their files in `/usr`.

```sh
six build stage0       # the stage0-posix tools, in 15 seconds
six build mes          # GNU Mes and its C library, in 5 minutes more
six build tcc          # tcc-mes in 5 more, then three rounds of TinyCC in seconds
six build tcc-0.9.27   # the released TinyCC, and a program that it compiles
six build make         # GNU Make 3.82, in half a minute
six build gcc-4.7.4_0  # live-bootstrap's steps up to its first C++ compiler, in an hour and a half
six build steps        # all of them, up to GCC 10.5.0, and a C++ program that it compiles, in as long again
six build oils         # Oils 0.38.0 in a minute and a half, and a line from osh and from ysh
```

The times are of 8 CPUs that other builds shared. The programs are for 32-bit x86,
which Guix also bootstraps x86-64 from. They run on an x86-64 Linux whose kernel runs
32-bit programs.

## The stages

Each group of the plan is a stage, and `six` lists them. From Bash on, each step is
a group of its own, named as its package is, such as `gcc-4.7.4_0`. The table has
those under `steps`, the group that builds them all.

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
| `steps` | TinyCC 0.9.27, Make | `patch` 2.5.9, `gzip` 1.2.4, `tar` 1.12, `sed` 4.0.9, `bzip2` 1.0.8, 61 programs of coreutils 5.0, `yacc` from oyacc 6.6, and Bash 2.05b, each with the tools before it |
| `steps` | Bash, `tcc-boot2` | TinyCC 0.9.27 as a package, which Bash and `tar` make |
| `steps` | that TinyCC | musl 1.1.24, then a TinyCC that links it, then both once more |
| `steps` | TinyCC, musl | grep 2.4, sed, bzip2, m4 1.4.7, the yacc and lex of heirloom-devtools, flex 2.5.11 then 2.6.4, Bison 3.4.1 in three rounds, diffutils 2.7, coreutils 5.0 and 6.10, gawk 3.0.4 |
| `steps` | TinyCC, Bison | Perl 5.000, 5.003, 5.004_05, 5.005_03 and 5.6.2, each with the one before |
| `steps` | Perl 5.6.2 | autoconf 2.52 to 2.69 and automake 1.6.3 to 1.15.1, in 18 steps, with help2man 1.36.4 and libtool 2.2.4 |
| `steps` | TinyCC | binutils 2.30, then musl 1.1.24 and TinyCC once more |
| `steps` | TinyCC, binutils | GCC 4.0.4, findutils 4.2.33, musl 1.2.5, the headers of Linux 4.14, and GCC 4.0.4 again |
| `steps` | GCC 4.0.4 | util-linux, e2fsprogs, dhcpcd, kbd, Make 3.82, ed and bc; then musl 1.2.5 again, curl 8.17.0, Bash 5.2.15, xz 5.6.4, file, libtool 2.4.7, tar 1.34, coreutils 9.4, pkg-config, Make 4.2.1, GMP, MPFR, MPC, flex 2.5.33, Bison 2.3 and zlib |
| `steps` | GCC 4.0.4 | Perl 5.8.9 to 5.42.0 in 12 steps, with automake 1.16.3, autoconf 2.71 and Bison 3.6.4 to 3.8.2 on the way; OpenSSL 3.6.0, curl with it, and patch 2.8 |
| `steps` | GCC 4.0.4 | GCC 4.7.4, with a C++ compiler and its library |
| `steps` | GCC 4.7.4 | binutils 2.41 and musl 1.2.5 again; Python 2.0.1, 2.3.7, 2.5.6, 3.1.5, 3.3.7, 3.4.10, 3.8.16 and 3.11.1, each with the one before; gperf, gettext 0.26, texinfo 7.2 and libffi on the way |
| `steps` | GCC 4.7.4 | libunistring, the Boehm collector, Guile 3.0.11, which, grep 3.12, sed 4.8 and autogen 5.18.16, which GCC's build needs |
| `steps` | GCC 4.7.4 | GCC 10.5.0 |
| `oils` | GCC 10.5.0 | Oils 0.38.0: `osh` and `ysh`, one program that needs no other file |

[Stage0.roc](Stage0.roc) has each command of stage0-posix's three kaem scripts as one
action, 80 in all. Six does what `kaem-0` and `kaem` do there, which is to run the
commands in order. [Mes.roc](Mes.roc), [Tcc.roc](Tcc.roc) and [Make.roc](Make.roc)
follow the `pass1.kaem` of live-bootstrap's steps `mes-0.28`, `tcc-0.9.26`,
`tcc-0.9.27` and `make-3.82`, with an action for each command.

From there, a step is one action, and [Steps.roc](Steps.roc) no longer transcribes
anything. It has live-bootstrap's manifest as a list, with a line for each directive
that changes what later steps see: `Build("gcc-4.7.4")` for a `build:`, `Uninstall`,
and three of the `improve:` scripts. A step's place in the list gives the rest: the
script that it runs, which is `pass2.sh` for the second build of a package, the name
of its package, such as `musl-1.1.24_2`, and the settings that live-bootstrap has by
then. Its action runs live-bootstrap's own script: kaem runs `pass1.kaem` for the
eight steps up to Bash, and then Bash runs `helpers.sh`, which builds the package,
compares it with `SHA256SUMS.pkgs`, and installs it.

The root of that action is made of layers. The first has what the stages before it
installed in `/usr`. Each step's output is one more: its package, unpacked, and the
package itself. The steps after it lay it on their root, by the step's name. An
`uninstall:` is a layer too, one that takes files away. So the plan has no state
between steps but the list, and a change to one step rebuilds it and those after it.
[Distfiles.roc](Distfiles.roc) has the archives that the steps unpack, with the hashes
of live-bootstrap's `sources` files. A step sees its own archives and no others.

[Oils.roc](Oils.roc) builds Oils on the root that the last step leaves. GCC 4.7.4 is
the chain's first C++ compiler, 27 builds earlier, and takes `-std=c++11`, but it cannot
build Oils 0.38.0. It loses its place in a raw string that is the argument of a macro,
takes a class with a deleted constructor for no aggregate, and has no `[[noreturn]]`.
With those three rewritten, all 37 files compile, and the link fails: Oils formats
strings with `std::regex`, which GCC's library has from 4.9 on.

## What the results are checked against

The plan uses the versions that live-bootstrap pins: stage0-posix 1.9.1, Mes 0.28,
nyacc 1.00.2, a TinyCC 0.9.26 that MesCC can compile, TinyCC 0.9.27, Make 3.82 and so
on. Guix pins stage0-posix 1.6.0,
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
- `steps` runs live-bootstrap's own checks, and a step that fails one fails the
  build. The eight scripts for kaem compare what they install with their `.checksums`
  files: 69 programs, and all match. `helpers.sh` compares each package that it makes
  with `SHA256SUMS.pkgs`, and all 138 are the same bytes, from `tcc-0.9.27_0` to
  `gcc-10.5.0_0`. The last GCC then compiles a C++ program with musl, which runs.
- `oils` has no hash to match, since nobody publishes one for this compiler. Its
  action unpacks the release, whose SHA-256 the plan pins, and builds it as its
  `INSTALL.txt` says, without readline and with no shared library. A second action
  has only the program, and runs a line of `osh` and one of `ysh`.
- The archives of Mes, nyacc, both TinyCCs and Make, and the 277 of
  [Distfiles.roc](Distfiles.roc), have the SHA-256 that live-bootstrap's `sources`
  files name. [six.lock](six.lock) has the hashes of the others, which Six recorded.
  Those are the repositories of stage0-posix 1.9.1 at the commits of its submodules,
  and live-bootstrap at its commit.

## Where Six stood in the way

Six's core has eight changes for this plan.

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
- **`Build.overlay` lays a kept tree on a directory, and on the root.** An earlier
  result could not be an action's file system: each action of `Tcc.roc` lists the
  compiler, the headers and the libraries that it needs, one input for each file. An
  output directory holds no link, and a root needs `/bin` to lead to `usr/bin`. Now
  an output that `Build.tree` keeps, links and all, is a layer: with the path `""`,
  the action gets a copy of each of its entries in its root, over those of the layers
  before it. So a step's inputs are the steps before it, by name.
- **A fetched archive can link to its own directories.** live-bootstrap's has one such
  link, and Six failed on it. The plan fetched 13 of its files one by one. A linked
  directory is a copy now, as a linked file was.
- **A layer can take a file away.** live-bootstrap uninstalls the yacc that it built
  Bison with, and each Perl once a later one works. A layer could only add. Now a
  file `.wh.NAME` in a layer removes `NAME` from the layers before it, as in an OCI
  image, and the step's action writes one for each path that `uninstall` removed.
- **A kept tree can hold a link to an absolute path.** grep installs `egrep` as a link
  to `/usr/bin/grep`, and Six failed with `InvalidLink`. In a root made of layers,
  that path is the file of another layer, so the link is kept as it is.
- **Every file of a layer is as old as the others.** Six copied a layer's files with
  the time of each copy. Guile takes a compiled module that is older than its source
  for stale and compiles it again, and its own compiler it then runs in the
  interpreter: the step after Guile, autogen, did not end. live-bootstrap unpacks
  packages whose files all have the time 0, and now a layer's files have it too.
- **An action with its inputs as the root runs as the user 0,** without its powers,
  as live-bootstrap does in bubblewrap. Other actions are the user 1000. The sandbox
  has no other user, so `tar` needs `--no-same-owner` there, which live-bootstrap's
  scripts pass.
- **Layers are mounted where the host can mount them.** By GCC 10.5.0 there are
  150 layers, with 1.3 GB in 42,000 files, and a copy of each takes 54 seconds
  before an action that compiles one file. Where bubblewrap can make an overlay
  mount, which it has from 0.11 on, the store's trees are its lower directories
  and the action writes above them, so nothing is copied. Over 101 layers of 860
  MiB in 30,000 files, an action that lists the root takes 0.4 seconds mounted and
  3.0 seconds copied on a machine that can do both. Six tries one such mount
  and copies the layers where it fails. It fails with `Permission denied` on the
  machine that built this, where bubblewrap runs inside a container, so these
  builds copied. A kept tree has the same modes and ages in the store as a copy of
  it, so that an action sees the same files either way.

The rest are limits that the plan works around.

- **A layer cannot go through a link of an earlier layer.** After `/usr/sbin` leads
  to `bin`, util-linux packs its programs in `usr/sbin`, and its layer failed with
  `OverlappingInputPath`, where live-bootstrap's `tar` follows the link. So each
  step unpacks its package through the same four links, and its layer has the files
  where they lead. Six could not do that by itself without rules for links that
  leave the root.
- **An output cannot be what an action changed in its root.** The eight scripts for
  kaem install straight into `/usr/bin`. The plan names what each installs, 61
  programs for coreutils, and its action copies them to the output. The later steps
  need no list, since `helpers.sh` installs to a directory of its own and packs it.
- **A lock cannot name the output of a task.** A layer is an input, so each action
  lists its layers, and no other plan can say `toolchain: tcc` and have the files of
  this bootstrap.
- **An action does not learn how many CPUs it may use.** The plan gives `make` four
  jobs before Bash, and tells live-bootstrap to use eight after. Six runs up to eight
  actions at once, and knows nothing of the jobs inside one. These steps follow each
  other, so only one runs at a time.
- **Inputs as the root do not work on Windows,** where Six runs actions in WSL and
  its script there binds a toolchain as the root. The build fails with
  `UnsupportedPlatform`.
- **Another project's package cannot use either lock.** Six holds those to the
  toolchains that it carries, so this plan is not yet a package that others can use.
- **`Build.fetch` follows no redirect and takes one URL.** GitHub serves a release's
  files through one, so the plan cannot fetch the `stage0-posix-1.9.1.tar.gz` that a
  hash from Guix or GitHub would pin, or nyacc and oyacc from their releases. It
  fetches each submodule from `codeload.github.com` instead, and those two from a
  mirror. Guix lists several mirrors for each source. live-bootstrap's own mirror
  sent 65 KB a second while this was built, so `Distfiles.roc` names the publisher
  for the large archives, and cannot name both. Six also refuses `http:`, which
  live-bootstrap's sources use for Perl and the Unicode tables. Their hosts serve
  the same files over `https:`.
- **Six unpacks `.tar.gz` only.** TinyCC 0.9.27 and Make come as `.tar.bz2`, which
  `Build.fetch` takes as one file. `Stage0.unpack` is an action that unpacks it with
  the bootstrapped `unbz2` and `untar`, as live-bootstrap does. That `untar` cannot
  unpack live-bootstrap's own archive from GitHub: it puts every file whose path is
  over 100 bytes in the wrong place. So Six unpacks that one, where a link becomes a
  copy, which is what live-bootstrap makes of Mes's two links by hand.
- **An output is a file in `/tmp/out`, or a directory under the inputs.** MesCC names
  the strings of a program after the file that it writes, as the command line has it.
  To get `_string_libc.s_0` and not `_string_/tmp/out/libc.s_0`, it has to write to
  its own directory. So `Mes.mescc` starts it in an output directory, with `RunIn`,
  and every other path goes through `..`.
- **An artifact input has no `exclude`.** live-bootstrap deletes two generated files
  of Mes before it builds. Here they stay, and nothing reads them. nyacc's generated
  tables are a whole directory, which an output directory can hide.
- **A plan names every command, up to Make.** The 80 actions of `Stage0.roc` are a
  transcript of the kaem scripts, with each file that a command reads as an input.
  Make's 27 C files are 27 actions, which Six runs side by side. A step of
  `Steps.roc` is one action for a whole script, which is less to write and to key,
  and runs nothing side by side.
- **`result` has one file for each name.** The stages check themselves with tasks
  whose output is `checked`, several compilers write a `libc.a`, and every step has
  a `root`. Six leaves those out of `result` and says so. They are in its store.
- **The sandbox does not hide how the host confines it.** Bison 3.8.2 was the one
  package with another hash. Its `configure` makes directories until their path is
  twice as long as `PATH_MAX`, to see what `getcwd` does then. Where AppArmor confines
  the process, as on the machine that built this, `mkdir` fails at 8192 bytes, the
  test has another answer, and Bison links another `getcwd`.
  live-bootstrap gives `tar` and `coreutils` the answer for that reason, and
  `Steps.roc` gives it to this step. Six cannot tell that a result depends on such
  a thing.
- **Six does not know which CPU an action's program is for.** The plan builds x86
  programs on every host, and works only where the kernel runs them.

What needed nothing: the seed runs as an input like any other file, its execute bit
comes from the archive, and Six gives every output the same mode, though `hex0` makes
its files private.
