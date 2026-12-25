# zpatch

`zpatch` applies unified, context and normal diffs, also as git writes them, to files
below the current directory, as GNU patch does. Pure Zig, no libc on Linux.

    zpatch -p1 < change.patch
    zpatch -R -p1 --dry-run -i change.patch

Exit status: 0 all applied, 1 some hunks were not, 2 trouble. `zpatch --help` lists the
options.

## What a patch may touch

A patch is untrusted. A name in it is used only if it is relative, has no `..` and no
newline, and leads through no symbolic link; also not through one that the same patch
makes. Folders are opened one below the other without following links, so a link put
there meanwhile does not help either. Files, backups and rejects are written under a
random name first and then moved into place, so a link with their name is replaced, not
followed. A git patch can make a symbolic link only if its target stays below the current
directory. No program is ever run. `test/safety.py` checks this with the shapes of
CVE-2010-4651, CVE-2015-1196, -1395, -1396, CVE-2018-1000156 and CVE-2019-13638.

Files named on the command line (ORIGFILE, `-o`, `-r`, the folder in `-B`) are the user's
and may be anywhere.

Looking for the places of hunks in one file ends with an error after 2^28 line
comparisons. The patch and each file are held in memory whole.

## As a module

`build.zig` exposes the module `zpatch` (`src/patch.zig`): a parser, a hunk applier and a
reject writer on memory the caller supplies. It opens nothing and trusts no name; what the
names may touch is the caller's to decide. `src/tests.zig` shows how the parts fit.

## Differences from GNU patch 2.8

- Not supported: ed scripts (`-e`), `--merge`, `-D`, `-Z`, `-T`, `-g`,
  `--follow-symlinks`, `--quoting-style`, and git's binary patches, which are reported.
- GNU patch follows links to folders that stay below the current directory, and makes
  links that lead outside. zpatch does neither.
- Rejects always say when there is no newline at the end of a file, and have the stars and
  dashes of the context format; GNU's can lose both.
- A file without a newline at its end gets one before lines are added after it.
- If a name with more folders and one with a longer last part both exist, the manual's
  rule holds: fewest folders first. GNU 2.8.1 can find neither.
- A hunk that would fit reversed is offered as "Reversed" in fewer cases: only where
  undoing it would work.
- In a dry run, later patches see what earlier ones would have done.

## Tests

`zig build test` runs the module's tests, `test/safety.py`, and a short comparison with
the GNU patch installed, if there is one. For a longer one:

    test/compare_gnu.py ZPATCH --seconds 60

It makes files and patches (with GNU diff) and compares words, exit status and every file
left behind. It skips cases where GNU patch is known to be wrong and prints their number;
the script names each reason. `src/testdata/gnu-patch.txt` holds 120 cases with the
results of GNU patch 2.8.1 (`tools/gen_vectors.py`). Of the 49 test files of GNU patch
2.8, 42 pass. The others:

| test | why |
|---|---|
| `ed-style` | skipped: needs `ed` |
| `dash-o-append`, `preserve-mode-and-timestamp` | the first fails with GNU patch too; the second needs `-Z` |
| `symlinks` | 32 of 43 checks pass; the others follow links, or make ones that lead outside |
| `bad-filenames` | 10 of 14: names with a newline are refused earlier and in other words, and absolute ones also when the current directory is `/` |
| `git-cleanup`, `mangled-numbers-abort` | only the words around a fatal error differ |
