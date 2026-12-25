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
and may be anywhere. If one is a device or a pipe, such as `-r /dev/null`, it is written
to and stays what it is. A file made by `-o` has no rights that the patched files lack.

A patched file keeps its owner and group if the user may give them. HUP, INT and TERM
leave each file as it was or as it will be, and no temporary file.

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
- Undoing a git patch that copies a file takes the copy away. GNU patch changes the
  original instead.
- `-V none` makes no backup, also with `-b`; GNU makes a numbered one.
- A hunk that ends too early is an error; GNU writes it to the rejects.
- In a dry run, later patches see what earlier ones would have done.

## Tests

`zig build test` runs the module's tests, `test/safety.py`, and a short comparison with
the GNU patch installed, if there is one. For a longer one:

    test/compare_gnu.py ZPATCH --seconds 60

It makes files and patches (with GNU diff) and compares words, exit status and every file
left behind. It skips cases where GNU patch is known to be wrong and prints their number;
the script names each reason. About one patch in 10,000 still differs, where GNU patch adds
the lines of a "new" file to one that is there, or where the folder of an empty backup
changes which name it takes next. On 25 Dec 2026: 17,359 patches, 16 with other words or
files, all since explained by those two, by `--posix`, or by the reasons in the script.

    test/compare_history.py ZPATCH REPO...

applies git's own diff of each commit forwards and backwards, and the changes of files to
versions before the ones they were made for, next to GNU patch. On 25 Dec 2026, over this
repository and another one: 2443 commits (157 left out: binary files, links, submodules)
and 8171 changes, of which 5351 fitted and 2820 did not; 0 differ.

`src/testdata/gnu-patch.txt` holds 120 cases with the
results of GNU patch 2.8.1 (`tools/gen_vectors.py`).

    test/gnu_suite.sh ZPATCH patch-2.8/tests

runs GNU patch's own tests: of 49 files 42 pass, 6 fail, 1 is skipped (GNU patch itself
fails 3 in the same runner). Those that do not pass:

| test | why |
|---|---|
| `ed-style` | skipped: needs `ed` |
| `dash-o-append`, `preserve-mode-and-timestamp` | the first fails with GNU patch too; the second needs `-Z` |
| `symlinks` | 32 of 43 checks pass; the others follow links, or make ones that lead outside |
| `bad-filenames` | 10 of 14: names with a newline are refused earlier and in other words, and absolute ones also when the current directory is `/` |
| `git-cleanup`, `mangled-numbers-abort` | only the words around a fatal error differ |
