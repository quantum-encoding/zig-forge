# Converting a utility to libc-free Zig

Goal: every utility is one static program with no libc on x86_64 and arm64 Linux, behaves
like GNU's, and keeps working on macOS. `status.json` says where each one stands.

"No C" means: no libc linked on Linux, no `@cImport`, no C source. macOS has no stable system
call interface, so the same source goes through libSystem there, inside `lib/core/sys.zig` only.

## Steps

1. Read the GNU manual page for the tool, then the old source. Trust neither the old source nor
   its comments; `audit/cases/<tool>.t` says what is known to differ.
2. Add cases first: options, edge cases, errors, empty and binary input, bad UTF-8, `/dev/full`,
   closed pipes, special files, and for anything that writes, what is left when it fails.
3. Write `src/main.zig` on `lib/core`, usually from nothing. Shape:

       pub const std_options = core.std_options;
       pub fn main(i: core.Init) u8 {
           return core.start(i, "zfoo", help, run);
       }
       fn run(args: []const []const u8) u8 { ... }

4. `lib/convert-build.sh zfoo` writes `build.zig`. Do not edit it by hand: that file marks the
   tool as converted.
5. Existing tests stay, in `src/gnu_parity_test.zig`; they get the program's path as
   `build_options.zfoo_exe`. If a test disagrees with GNU itself, fix the test and say so.
6. Check, in this order (`ZIG` = the forge's Zig 0.17, code must also build with 0.16):

       cd lib && zig build test                                  # if you touched your lib file
       cd zfoo && zig build test
       audit/build.py --tools zfoo --targets native --test
       audit/build.py --tools zfoo --targets x86_64-linux,aarch64-linux
       sudo audit/parity.py --bin DIR --tools zfoo -v            # on the test machine
       sudo audit/syscalls.py --bin DIR --tools zfoo --out x.json

7. Update `status.json` with `audit/status.py`, never by hand. Add known gaps to its `GAPS`.
8. Commit one tool, or a few small ones, at a time, with cases passed before and after.

Done means: builds for macOS, x86_64 and arm64; `libc` is false in the build results; every
case passes or is listed as a gap; the tool's own tests pass; no slower than before or than GNU
by a margin a user would notice.

## The shared module

| File | What for |
|---|---|
| `core.zig` | start-up, `out`, `warn`/`fail`/`die`, `usageErr`, quoting `qa` `qf` `q`, memory |
| `sys.zig` | every system call; `Stat`; `Dir`; signals; `Error` is errno |
| `opts.zig` | getopt_long rules and messages; `choice` for `--opt=WORD` |
| `out.zig` `input.zig` | buffered output that remembers failure; lines and whole files |
| `quote.zig` | GNU quoting styles |
| `users.zig` `proc.zig` `procfs.zig` | passwd and group; exec, wait, signal names; `/proc` |
| `time.zig` `date.zig` | zones, strftime, durations; `date -d` text and digit stamps |
| `mode.zig` `size.zig` `glob.zig` `vercmp.zig` | chmod modes; 1K/1.5M sizes; fnmatch; version order |
| `regex.zig` | POSIX basic and extended regular expressions with GNU's extensions |
| `copy.zig` `remove.zig` `ls.zig` | tree copy (cp, mv, install); tree removal; listings |
| `text.zig` `scan.zig` `fs.zig` `digest.zig` | empty: one per group, for helpers of its tools |

Rules that prevent bugs found in the audit:

- Call the kernel only through `sys`. Never declare a libc function or a kernel struct in a tool:
  hand-written `struct stat` made several tools read the wrong fields on arm64.
- Utilities that still link libc get file metadata from `lib/core/cstat.zig`, for the same reason.
- Print through `core.out`. It writes at the shared file offset; Zig's default file writer writes
  at offset 0 and destroys what is already in a redirected file.
- Return a status from `run`; `core.start` flushes and turns a failed write into an error. A
  filter that can run for ever must also stop when `core.out.failed()`.
- Never skip a failed read or write in silence. Never remove a source before its copy is complete
  and closed.
- Walk trees through directory handles (`openAt`, `statAt`, `unlinkAt`), not joined paths.
- Memory comes from `core.arena` and lives until exit. A loop over unbounded input must reuse
  buffers or use its own arena.
- Messages: `qa` where GNU always quotes a name, `qf` where it quotes only if needed, `q` for
  option values. Compare with GNU's text, not from memory.
- `zig build` defaults to a debug build; ship `ReleaseSafe`, which keeps bounds checks.

## The test machine

`audit/parity.py` deletes and overwrites files as root. It runs only where `/etc/zcu-test-vm`
exists: use a throw-away Linux virtual machine with GNU's tools, never a machine that matters.

Runs can overlap: each works in its own folder, `/w-USER` unless `--work` says otherwise. Take
turns for anything that touches the whole machine: full disks, users, the clock, killing by name.
Run zkill, zpgrep and zpkill cases in a PID namespace:
`sudo unshare --pid --fork --mount-proc --kill-child python3 audit/parity.py ...`

## Building the set

    ./build-all.sh --arch x86_64 --out DIR      # or aarch64

Builds every utility named in `ship.txt`, converted or not, into `DIR/bin`, with `DIR/MANIFEST`
and `DIR/SHA256SUMS`. It fails, naming the utility and the error, if any of them does not build.
The manifest says which still contain libc. zsudo stays off the list until it has had a security
review.

## Groups

The remaining utilities are split into four groups that share no files. Each group edits only its
own tools, their case files, and its own file in `lib/core`. A change to any other shared file is
a commit of its own with a test; pull first and rerun `cd lib && zig build test`.

| Group | Its file | Start with |
|---|---|---|
| text | `text.zig` | tr, cut, uniq, head, tail, split, tee |
| pattern | `scan.zig`, and `regex.zig` | xargs, grep, sed, tar; then awk, jq |
| files | `fs.zig` | chmod, chown, chgrp, install, dd, shred, truncate, mktemp |
| system | `digest.zig` | sha*sum, base64, kill, pgrep, pkill, gzip, zstd |

`status.json` lists the members. Tools marked `decide` there need a decision first and belong to
no group. grep speed: `regex.zig` follows all paths at once, one character at a time; the pattern
group should add a lazily built DFA for searches that need no groups.
