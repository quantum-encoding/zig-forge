# zdiff

`zdiff` compares two files or two folders line by line and writes the changes in GNU
diff's normal, context or unified format; it writes no other format. Pure Zig, no libc on
Linux.

    zdiff -u old.c new.c
    zdiff -ruN old/ new/ > change.patch

Exit status: 0 the same, 1 different, 2 trouble. `zdiff --help` lists the options.

## As a module

`build.zig` exposes the module `zdiff` (`src/diff.zig`). It uses no operating system: the
caller supplies the allocator, the bytes, a random seed and a `std.Io.Writer`.

    const x: diff.Text = try .init(gpa, old);
    const y: diff.Text = try .init(gpa, new);
    const changes = try diff.compare(gpa, x, y, .{ .horizon = 3, .seed = seed });
    _ = try diff.render.write(w, x, y, changes, .{ .a = "old", .b = "new" }, .{ .style = .unified });

## Hostile input

The search is Myers' linear-space one, with an explicit work list in place of recursion.
Once it has taken 2^29 steps it looks less far for each further middle point, and again
after each 2^29 more. Such a result is still correct, but can be longer than GNU's.
`--minimal` turns this limit off. The line table is keyed with a random seed. Files are
held in memory whole, so their size is bounded only by memory.

## Differences from GNU diff 3.12

- Not supported: `-e`, `-n`, `-y` and its options, `-D`, the `--*-format` options, `-l`,
  `--from-file`, `--to-file`.
- Names are sorted by bytes on Linux, whatever the locale.
- Names equal but for case are sorted under `--ignore-file-name-case`; GNU leaves them in
  the order of the directory.
- With `-N` and a file missing on the command line, GNU 3.12 gives both headers the time of
  the epoch. zdiff gives the existing file its own.
- A symbolic link present on one side only, with `-N --no-dereference`, is reported as
  "Only in"; GNU reports an error.
- In UTF-8 locales GNU's `-Z` tells `a<space><tab>` from `a<tab><space>`, and `-E -Z`
  tells `<tab>b` from `<space><tab>b`. zdiff takes both pairs as equal.
- `[[:alpha:]]`, which `-p` uses, is only close to glibc's beyond ASCII, and paths with
  both `'` and an inner `#` or `~` are quoted differently in messages (both `lib/core`).

## Tests

`zig build test` runs the module's tests, then compares the program with the GNU diff
installed, if there is one. For longer runs:

    test/compare_gnu.py ZDIFF --seconds 60 [--trees]
    test/compare_history.py ZDIFF REPO...
    test/gnu_suite.sh ZDIFF diffutils-3.12/tests

Results of 25 Dec 2026, against GNU diff 3.12: 31,007 generated pairs in one run, 0
differ; 10,348 changed files from the history of this repository and another one, 0
differ, and GNU patch gets the new version from each; of GNU's own 27 tests of diff 24
pass, 2 are skipped (they need valgrind and another kernel) and `large-subopt` fails, as
GNU expects of its own diff.

`src/testdata/gnu-diff.txt` holds hashes of what GNU diff 3.12 answers for 208 generated
pairs (`tools/gen_vectors.py`). `src/fold.zig` holds glibc's lower case table
(`tools/gen_fold.py`). `MUTATIONS.md` records which broken rules the tests notice.
