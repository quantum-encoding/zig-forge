# zigix-shell

`zigix-shell` is a POSIX shell (`sh`) for Zigix and Linux, and for macOS during development: the
shell command language of POSIX.1-2024 for scripts, `sh -c` and standard input, and interactive
use with job control, line editing, history and completion.

It is pure Zig with no dependencies. The core makes no operating-system calls: the embedder
supplies a `Sys` table (`src/sys.zig`), and `src/posix.zig` is the one for Linux and Zigix
(system calls, no libc) and macOS (libSystem). [DESIGN.md](DESIGN.md) explains the structure.

```sh
zig build                          # zig-out/bin/sh
zig build test                     # unit, recorded scripts, editor, fuzzing; freestanding check
zig build test -Dfuzz=20000 -Dfuzz-seed=7    # a longer fuzzing run, other seeds
zig build freestanding             # the core for x86_64- and aarch64-freestanding
python3 tools/pty-test.py zig-out/bin/sh     # interactive use on a real pseudo-terminal
```

## What it does

- **Language**: pipelines, lists, `!`, `&`; `if`, `for`, `while`, `until`, `case` (with `;&`),
  `{ }`, `( )`, functions; all redirections and here-documents; aliases; every parameter
  expansion of POSIX, `$(...)`, `` `...` ``, `$((...))`, `$'...'`; field splitting, pathname
  expansion, tilde expansion.
- **Options**: `-a -b -C -e -f -h -i -m -n -s -u -v -x`, `-o` with their names, `ignoreeof`,
  `nolog`, `pipefail`.
- **Built-ins**: all special ones, and `alias bg cd command echo false fc fg getopts hash jobs kill
  local printf pwd read test [ true type ulimit umask unalias wait`.
- **Interactive**: emacs keys, UTF-8 with wide and combining characters, Ctrl-R, bracketed paste
  (a pasted text runs only on Enter), completion of commands, variables and files, a history file
  (`HISTFILE`, `~/.sh_history` by default); process groups, Ctrl-Z, `fg`, `bg`, `jobs`,
  `kill %n`; the terminal's modes are restored after a job that was killed.

## What it does not do

- Nothing outside POSIX but `local` and `echo -n`: no arrays, `[[ ]]`, `<(...)`, `${x/a/b}`,
  `${x:1:2}`, `function`, brace expansion.
- `set -o vi` is accepted and changes nothing; the keys are always emacs's.
- Characters are UTF-8 or bytes, by `LC_ALL`, `LC_CTYPE` and `LANG`. There are no other
  locales: sorting is by byte, `[[:alpha:]]` and the other classes are ASCII, messages are English.
- No mail checks (`MAIL`, `MAILPATH`).
- A trap for a signal that arrives in the instant before `read` begins to wait runs when `read`
  ends, as in dash.

## Limits

Input is not trusted. Nesting is held to three quarters of the stack the process has ("nested too
deeply", status 2); words of one command to 1 GiB; alias substitutions to 10,000 a command;
descriptors to 2^20; an edited line to 1 MiB; the history to 32,768 entries and 8 MiB; candidates
of a completion to 5,000.

## Tests against others

Run on 25 Dec 2026 on Linux x86_64, with Zig 0.17.0 (forge patch 2). `zig build test` passes with Zig
0.16.0 too, which Zigix is built with.

**Yash 2.62's POSIX tests** (`tests/*-p.tst`, 122 files), by `tools/yash-posix.py`, with the same
runner for each shell. The suite is GPL-2.0, so it is fetched and checked, not kept here:
https://github.com/magicant/yash/releases/download/2.62/yash-2.62.tar.gz, SHA-256
`4ee4871dd041fe73e269351d68c1fccecfc892d99ef125473c30335f6df0d3ee`.

| shell | passed | not as required | skipped | files out of time |
|---|---|---|---|---|
| zigix-shell | 11,058 | 12 | 15 | 0 |
| dash 0.5.13.6 | 9,736 | 1,155 | 15 | 3 |
| bash 5.3.20 `--posix` | 9,072 | 1,638 | 15 | 3 |

A file that runs out of time (240 s) counts only the tests it got to. The 12 are listed with the
reasons in `tests/yash-posix.expected`, and the runner's `--expect` fails on any other set: 8 want
no message about a killed command, 3 want built-ins such as `echo` found in `PATH` first (dash
and bash do as this shell does in both), and one is a test the suite expects to fail that passes.

```sh
python3 tools/yash-posix.py --work DIR --shell zig-out/bin/sh --expect tests/yash-posix.expected
```

**dash and bash side by side**, by `tools/differential.py`: random scripts of the whole language,
comparing output, files written, status and whether there was a complaint. Of 6,000 (seeds from
2000, 10000, 20000 and 30000, 1,500 each), dash and bash agree on 4,893, and this shell does the
same in all of them. They differ on 1,105; it does as one of them in 1,080 of these, and in the
other 25 takes neither's side throughout. Two were not compared, because dash or bash did not end.
dash 0.5.13.6 is http://gondor.apana.org.au/~herbert/dash/files/dash-0.5.13.6.tar.gz, SHA-256
`26aac476f476cef391c600cb064417d82a5465d8fc7c4fd56158c276e86538c1`.

**Recorded scripts**, part of `zig build test`: 400 random scripts on which dash and bash agree
(`tests/goldens.txt`), 45 written ones likewise (`tests/cases.txt`), 2 with bash's answer alone
where dash does otherwise (`tests/cases-bash.txt`), and 2 for this shell's own limits
(`tests/cases-own.txt`).

**Pseudo-terminal**: 21 of 21 on Linux and macOS, looking at the kernel's side as well: who has the
terminal, process groups, process states, terminal modes.

**Mutations**: 41 of 41 noticed by the tests; see [MUTATIONS.md](MUTATIONS.md).

**On Zigix** it is `/bin/sh` and the login shell. In QEMU, x86_64 with KVM and aarch64 emulated, by
Zigix's `tools/shell-check.py`: 41 of 41 on both. That is editing, history, completion and job
control on the console and over SSH, which gives it a pseudo-terminal; the 444 recorded scripts of
`goldens.txt` and `cases.txt`; and the rescue shell. Zigix's `tools/shell-compare.py` also runs the
6,937 scripts that compare the utilities Zigix ships with GNU's, under this shell. Leaving out the
few that change from run to run, it does as busybox's shell on Linux in 6,862 of 6,875, and on Zigix
as on Linux in 6,753 of 6,867; the 114 are differences of the kernels.

## Where dash and bash differ

This shell follows POSIX where it decides, and otherwise one of the two. Some choices: `echo`
interprets backslashes, as dash's does; `set -u` applies in arithmetic, as in bash; a failed
expansion ends a script with status 2.
