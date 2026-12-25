# zmake

`zmake` is `make` for Zigix and Linux, and for macOS during development: it reads makefiles of
POSIX.1-2024 and of GNU make 4.4.1, and runs the commands that bring their targets up to date.

It is pure Zig with no dependencies. The core makes no operating-system calls: the embedder
supplies a `Sys` table (`src/sys.zig`), and `src/posix.zig` is the one for Linux and Zigix
(system calls, no libc) and macOS (libSystem). [DESIGN.md](DESIGN.md) explains the structure.

```sh
zig build                          # zig-out/bin/zmake
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-none     # static, 410 KB, for Zigix too
zig build test                     # unit, recorded makefiles, fuzzing; freestanding check
zig build test -Dfuzz=20000 -Dfuzz-seed=7    # a longer fuzzing run, other seeds
zig build freestanding             # the core for x86_64- and aarch64-freestanding
```

It calls itself by the name it was started with, so install it as `make`.

## What it does

- **Rules**: explicit, pattern, static pattern, suffix, double-colon and grouped (`&:`) rules;
  order-only prerequisites; `.WAIT`; second expansion; chains of implicit rules, with
  intermediate files removed at the end; `VPATH`, `vpath`, `-lname`; archive members
  `lib.a(x.o)`; the usual built-in rules and variables.
- **Variables**: `=`, `:=`, `::=`, `:::=`, `+=`, `?=`, `!=`, `define`, `override`, `export`,
  `private`, `undefine`; values for one target or pattern; every automatic variable.
- **Functions**: all of GNU make 4.4.1's but `guile`.
- **Directives**: conditionals, `include`, `-include`, `sinclude`, `vpath`, with makefiles that are
  themselves made and read again.
- **Special targets**: `.PHONY`, `.POSIX`, `.ONESHELL`, `.DELETE_ON_ERROR`, `.NOTPARALLEL`,
  `.INTERMEDIATE`, `.SECONDARY`, `.NOTINTERMEDIATE`, `.PRECIOUS`, `.SILENT`, `.IGNORE`, `.DEFAULT`,
  `.SUFFIXES`, `.SECONDEXPANSION`, `.LOW_RESOLUTION_TIME`, `.EXPORT_ALL_VARIABLES`.
- **Running**: `-j` with a job server that GNU make shares in both directions (fifo and pipe), `-l`,
  `-O`, `-n`, `-k`, `-q`, `-t`, `-B`, `-C`, `-W`, `-o`, `--shuffle`, `--trace`, `--debug`, `-p` and the
  other options.

## What it does not do

- `load` and `guile`: it has no plug-ins and no second language. `$(.FEATURES)` lists neither.
- `-t` on a member of an archive is an error.
- Messages are in English, `sort` is by byte.

## Where it differs from GNU make on purpose

- Intermediate files are removed newest first; GNU make names them in the order of its hash table.
- GNU make can remove a file that was there before it ran, when a chain of built-in rules leads
  through that file and fails. This one removes only what it made.
- A target of a double-colon rule that a pattern rule leads to stays. GNU make removes it as an
  intermediate file, though its manual says that a file named in a makefile is none.
- `$(intcmp -10,-9,...)`: -10 is less. GNU make 4.4.1 says that it is greater.
- The order in which exported variables are expanded, so which of two faulty ones is reported.
- `--version`, `--help` and the layout of `-p` are its own; the first line begins with `GNU Make 4.4.1`,
  because makefiles look for that.

## Limits

A makefile runs commands, so an unknown one is as dangerous as an unknown program. But reading one
does not crash: nesting of any kind (references, `$(call)`, includes, chains of prerequisites) is held
to three quarters of the stack the process has ("nested too deeply", status 2), and memory to 2 GiB
("virtual memory exhausted", status 2). There is no bound on time.

`tools/limits.py` runs both makes on makefiles that are large or never end. With the usual stack of
8 MiB, GNU make ends with a segmentation fault on a chain of 200,000 targets, on a chain of 100,000
variables and on `f = $(call f,x)`; zmake says "nested too deeply" to each. On an ordinary makefile with
40,000 files zmake took 0.44 s and 101 MiB, GNU make 0.30 s and 48 MiB.

## Tests against GNU make

Run on 25 Dec 2026 on Linux x86_64, with Zig 0.17.0 (forge patch 2). GNU make is 4.4.1,
https://ftp.gnu.org/gnu/make/make-4.4.1.tar.gz, SHA-256
`dd16fb1d67bfab79a72f5e8390735c49e3e8e70b4945a15ab1f81ddb78658fb3`.

**Its own test suite**, by `tools/suite.sh`: 1419 of 1424 pass. Four of the others differ in the order
of the removed files only. The fifth, in `functions/shell`, fails for GNU make on that machine too. Not
run are `features/load`, `features/loadapi` and `functions/guile`. The suite is under the GPL, so it is
fetched, not kept here; `tools/suite-expected.txt` is what the runner compares with.

**Real builds**, by `tools/compare-builds.py`. Each project is built twice from its release archive (URLs
and SHA-256 in the script). The output of `make -n`, of the build, of a second build that has nothing to
do, and of `make -n` after one source changed is the same, and so are all the files made, leaving out
debug information and logs. For the kernel `make -n` in a fresh tree is not compared. With more than one
job the lines are compared sorted.

| project | commands and messages of the build | files |
|---|---|---|
| Lua 5.4.7 | 44 lines | 112 |
| zlib 1.3.1, with its tests | 45 | 297 |
| bzip2 1.0.8 | 69 | 74 |
| musl 1.2.5 | 1,449 | 4,070 |
| SQLite 3.47.2 (autoconf) | 17 | 59 |
| GNU make 4.4.1 (automake) | 120 | 495 |
| redis 7.4.1 | 235 | 1,882 |
| git 2.47.1 | 1,307 | 5,803 |
| busybox 1.36.1, `allnoconfig` | 277 | 4,372 |
| Linux 6.12.6, `tinyconfig` | 3,443 | 88,912 |

Lua, zlib, bzip2 and busybox were also built with `programs/zigix-shell` as the shell of both makes, with
the same result.

**Random makefiles**, by `tools/differential.py`: variables, functions, conditionals and rules, run twice
each, comparing output, status and files. Of 4,000 (seeds from 40000), 3,958 are the same, 5 differ in the
order of words, and GNU make crashed on 14. Of the other 23, 9 are differences of the list above (files
that GNU make removes, double-colon targets, the order of exported variables), and 14 are details of
messages: `touch` said twice for a recipe with a `+` line under `-t`, a warning about `GNUMAKEFLAGS`, which
of two errors is reported, and which circular prerequisites are named.

**Recorded makefiles**, part of `zig build test`: 109 scripts (`tests/cases.txt`) with GNU make's answers
(`tests/goldens.txt`, written by `tools/record.py`). They pass on x86_64, as an aarch64 Linux program under
QEMU's user emulation, and on macOS, where three are left out.

**Fuzzing**, part of `zig build test`: makefiles of the language's own tokens, damaged real ones and noise,
run on a system that does nothing, with memory that is overwritten when it is given back.

**Mutations**: 31 of 31 noticed by the tests; see [MUTATIONS.md](MUTATIONS.md).

`zig build test` passes with Zig 0.16.0 too (macOS), which Zigix is built with. It has not been run on
Zigix itself.
