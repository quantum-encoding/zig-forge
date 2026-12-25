# zig_delta mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a
time and runs the tests on it. It switches off every check of the readers that refuses input
(`if (...) return error.X`), and makes the changes listed in `tools/mutations.txt`. A change
that does not compile does not count.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **74 of 76 were
noticed.**

The two that no test notices:

- `Applier:192`, differences that end too early. The end of the segment refuses them as well.
  It stays because it stops the work at once and not after all that the piece claims to copy.
- `Bzip2:224`, a block in which no byte occurs. Without it the block has only symbols for runs
  and none for its end, and is refused by the limit of a run.

Two show as an endless loop, not as a failed test: what stands behind the end of a patch
(`Applier:212` and `Applier:221`).

Earlier runs left 19 unnoticed. From them come `too-long.bz2`, `too-long-run.bz2`,
`copies-more.bsdiff` and `adds-more.bsdiff`, the 15 chosen merges in `merges.answers`, and the
tests of single checksums, code lengths, `Source`, and copies from both ends of the source.
Three checks that a later one made pointless were removed instead.
