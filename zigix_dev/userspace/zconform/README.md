# zconform

zconform makes a few hundred Linux system calls and reports every one this
kernel answers differently from Linux.

It is one static binary with no libc that runs unchanged on Linux and on
Zigix. Each check prints a line, `name=value`. `zconform --record` on Linux
writes those lines out; that record is built into the binary
(`golden-<arch>.txt`). Run with no arguments it makes the same calls and
prints, for every line that differs, what Linux answered and what this
kernel answered, then `[conform-test] Results: n/m passed`. zinit runs
`/bin/zconform` at boot.

What it does not take from this tree: system call numbers (Zig's Linux
tables), structure layouts (the Linux headers), expected values (recorded,
never written by hand).

Every call goes through one assembly routine that also checks the registers
the kernel must hand back unchanged; a group reports `regs.<group>=kept`, or
the numbers of the calls after which one changed.

Checks run in groups, each in its own child with a time limit: `numbers`
(every call with an argument Linux refuses in one particular way, which
finds a call at the wrong number or missing), `file`, `dir`, `pipe` (with
poll, epoll, eventfd), `process`, `signal`, `memory`, `time`, `socket`.
`group.<name>=exit 0` means the group ran to its end.

## Differences on purpose

`intended.txt` lists the checks Zigix answers differently from Linux by
design, each with the answer Zigix gives and a comment saying why. Such a
line is printed with `(on purpose)` and counted apart:
`Results: n/m passed, k different on purpose`. The exit status is 0 when
every check either matches Linux or gives its listed answer. A listed check
that gives any other answer is an ordinary difference.

## Adding a check

Add the call and one output line to a group in `main.zig`. The value must be
the same on every run and every machine: print `ok` for a descriptor or an
address (`E`), the number for a count (`V`), `yes`/`no` for a property (`B`).
Then record again on both architectures and look at the diff of the golden
files: the new lines, and nothing else, should have changed.

## Recording

- aarch64: on an aarch64 Linux machine, `sudo /abs/path/zconform-aarch64 --record`.
- x86_64: `oracle/record-x86_64.sh` boots a stock distribution kernel under
  QEMU with `oracle/init.zig` as init and zconform as the only other file.

The lines both architectures have must agree between the two records
(`misc.uname.machine` aside); a line that does not is an artefact of where
it was recorded, and the check needs fixing before the record is used.
