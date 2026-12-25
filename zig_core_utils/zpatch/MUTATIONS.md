# Mutation tests

Each mutation breaks one rule in a copy of the source. Those in the module run its tests;
those in the program (`main.zig`, `safe.zig`) run `test/safety.py` and three seconds of
`test/compare_gnu.py`. Run again with:

    python3 tools/mutate.py ~/.local/zig-0.17.0-p2/zig

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 35 mutations, 35 red.

The first run caught 20. Three mutants did not compile; ten survived. What they led to:

- `safety.py` only looked outside the folder. Where one defence was gone the next one still
  held, so nothing showed. It now also checks what is in the folder and what is said.
- The module had no test for places before the expected one, for ties, for hunks out of
  order, or for the order of lines in an undone hunk. Each has one with GNU patch's answer.

The two about undone copies came with that rule, after the history of real repositories had
shown it to be missing.

| mutation | result | tests red |
|---|---|---|
| `absolute-name`: absolute names are accepted | red | safety: an absolute name |
| `dot-dot`: names with .. are accepted | red | safety: .. after a folder that exists; .. once a component is stripped; CVE-2010-4651: a name with .. |
| `follow-folders`: links to folders are followed | red | safety: a folder below a link; a folder for backups below a link; a folder that is a link already |
| `follow-file`: a file that is a link is read through | red | safety: a file that is a link already |
| `write-in-place`: files are written where they are, through links | red | safety: a link in place of the rejects; two changes and a backup; comparison with GNU patch |
| `link-target`: links that lead outside are made | red | safety: CVE-2015-1196: a link to a file outside, then written to; CVE-2015-1196: a link to a folder outside, then used |
| `pending-link`: a name through a link made by the same patch is noticed only when writing | red | safety: a link inside, and a file through it |
| `dry-run`: a dry run changes files | red | safety: CVE-2015-1196: a link to a folder outside, then used; CVE-2015-1396: a link, and a second one through it; a folder for backups below a link |
| `name-choice`: of several files another is chosen | red | safety: of two files that exist, the one in the nearer folder |
| `strip-count`: one component too few is stripped | red | safety: a good link; a good patch after a bad one; a link inside, and a file through it; comparison with GNU patch |
| `in-the-way`: a new file is added to one that is there | red | safety: a new file where there is one |
| `deletes`: a file is removed though it has other contents | red | comparison with GNU patch |
| `undo-copy`: undoing a copy changes the original | red | safety: undoing a copy leaves the original; undoing a copy that has changed since |
| `undo-changed-copy`: undoing a copy removes it though it has changed | red | safety: undoing a copy that has changed since |
| `backup`: a second backup replaces the first | red | safety: two changes and a backup; comparison with GNU patch |
| `status`: failed hunks do not show in the exit status | red | comparison with GNU patch |
| `in-order`: a hunk may go before lines already changed | red | the place nearest to the expected one, never before an earlier hunk |
| `settled`: deleted lines stay | red | the results of GNU patch 2.8 on 120 patches; manual: a context and a normal diff, forwards and backwards; the place nearest to the expected one, never before an earlier hunk; blanks can be ignored |
| `start-anchor`: a hunk at the start of the file fits anywhere | red | a hunk with less context belongs at the start or the end |
| `end-anchor`: a hunk at the end of the file fits anywhere | red | the results of GNU patch 2.8 on 120 patches |
| `fuzz-ends`: lines to be ignored are compared | red | the results of GNU patch 2.8 on 120 patches |
| `nearest`: places before the expected one are given up | red | the place nearest to the expected one, never before an earlier hunk |
| `tie`: of two places as close the wrong one is taken | red | the place nearest to the expected one, never before an earlier hunk |
| `offset-carries`: the offset of a hunk is not used for the next | red | the results of GNU patch 2.8 on 120 patches |
| `newline-joins`: a line without a newline is joined to the next | red | the results of GNU patch 2.8 on 120 patches |
| `work`: the search has no end | red | searching is limited |
| `fuzz-clamp`: more lines than there are can be ignored | red | any bytes are parsed or refused, and what applies stays in bounds |
| `no-newline`: a missing last newline is not understood | red | the results of GNU patch 2.8 on 120 patches |
| `counts`: too many deleted lines end the hunk without a word | red | never ends: malformed hunks are refused; any bytes are parsed or refused, and what applies stays in bounds |
| `mangled`: halves that disagree are accepted | red | malformed hunks are refused |
| `empty-range`: lines are added one line too early | red | the results of GNU patch 2.8 on 120 patches |
| `epoch-zone`: the epoch is known in one zone only | red | names: tabs, quotes, blanks, and a time at the epoch in any zone |
| `nul-name`: a quoted name may hold a NUL | red | names: tabs, quotes, blanks, and a time at the epoch in any zone |
| `reversed-order`: undone hunks add before they delete | red | an undone hunk deletes before it adds |
| `reject-marks`: rejected changes lose their mark | red | manual: a rejected hunk is written as it came |
