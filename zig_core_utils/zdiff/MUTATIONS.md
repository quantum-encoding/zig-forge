# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the module's tests. Run
again with:

    python3 tools/mutate.py ~/.local/zig-0.17.0-p2/zig

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 32 mutations, 32 red.

What the runs changed:

- `tabs-column`, `section-length`, `settle-quarter` and `best-forward` survived at first.
  The first two got tests of their own with GNU diff's answers, the others more shapes of
  recorded vectors.
- "The end is trimmed though only one text ends with a newline" changed no result, because
  the last bytes of such texts differ anyway. The check it removed is gone.
- An earlier run stopped tests by the clock. On a busy machine that counted slow tests as
  caught mutants, so the limit is now on processor time, and the unchanged source must
  pass before any mutant is judged.

| mutation | result | tests red |
|---|---|---|
| `forward-step`: the forward search prefers the other of two equal paths | red | the results of GNU diff 3.12 on 208 generated pairs |
| `backward-step`: the backward search takes a worse path | red | Myers 1986, figure 1: ABCABBA becomes CBABAC in five steps |
| `overlap`: a meeting of the searches on the last diagonal is missed | red | never ends: the results of GNU diff 3.12 on 208 generated pairs |
| `cost-limit`: the search gives up earlier than GNU's | red | the results of GNU diff 3.12 on 208 generated pairs |
| `best-forward`: another of the equally good points is taken when giving up | red | the results of GNU diff 3.12 on 208 generated pairs |
| `tired`: the limit never drops, so hostile input stays slow | red | random texts stay cheap |
| `set-aside`: very common lines are never set aside | red | the results of GNU diff 3.12 on 208 generated pairs |
| `set-aside-many`: the limit for common lines does not grow with the text | red | the results of GNU diff 3.12 on 208 generated pairs |
| `settle-quarter`: runs with more unsure lines are dropped | red | the results of GNU diff 3.12 on 208 generated pairs |
| `settle-group`: long groups of unsure lines are dropped | red | the results of GNU diff 3.12 on 208 generated pairs |
| `thin-end`: unsure lines near the end of a run stay dropped | red | the results of GNU diff 3.12 on 208 generated pairs |
| `slide-up`: changes do not slide up | red | the results of GNU diff 3.12 on 208 generated pairs |
| `slide-down`: changes do not slide down | red | the results of GNU diff 3.12 on 208 generated pairs |
| `slide-level`: changes do not go back up to line up with the other text | red | the results of GNU diff 3.12 on 208 generated pairs |
| `horizon`: changes at the start have no room to slide | red | the results of GNU diff 3.12 on 208 generated pairs |
| `horizon-end`: changes at the end have no room to slide | red | the results of GNU diff 3.12 on 208 generated pairs |
| `newline-counts`: a missing last newline is lost when case is ignored | red | the results of GNU diff 3.12 on 208 generated pairs |
| `hash-only`: lines with nearly the same hash count as equal | red | the results of GNU diff 3.12 on 208 generated pairs; the changes give the second text, for any bytes, and however little work is allowed |
| `space-amount`: blanks at the end of a line count | red | the results of GNU diff 3.12 on 208 generated pairs |
| `tabs-column`: a tab always takes a full tab stop | red | a tab reaches the next multiple of eight columns |
| `blank-lines`: a line of blanks is not blank under -b and -w | red | the results of GNU diff 3.12 on 208 generated pairs |
| `pass-over-new`: added lines are not looked at | red | the results of GNU diff 3.12 on 208 generated pairs |
| `last-line`: the last byte of an unfinished line is lost | red | the results of GNU diff 3.12 on 208 generated pairs; the changes give the second text, for any bytes, and however little work is allowed |
| `hunk-join`: neighbouring hunks are not joined | red | the results of GNU diff 3.12 on 208 generated pairs |
| `hunk-ignored`: a passed-over change before another splits the hunk | red | the results of GNU diff 3.12 on 208 generated pairs |
| `range-empty`: an empty range names the line after it | red | the results of GNU diff 3.12 on 208 generated pairs |
| `context-mark`: changed lines are marked as deleted | red | manual: context format with one line of context; the results of GNU diff 3.12 on 208 generated pairs |
| `context-half`: the new half is written though nothing was added | red | the results of GNU diff 3.12 on 208 generated pairs |
| `missing-newline`: a missing last newline is not shown | red | the results of GNU diff 3.12 on 208 generated pairs |
| `expand`: tabs are written with a full tab stop | red | the results of GNU diff 3.12 on 208 generated pairs |
| `section-length`: the function name is longer than 40 bytes | red | the function in a hunk's header is cut to 40 bytes |
| `section-reuse`: a function found earlier is forgotten | red | the function in a hunk's header is cut to 40 bytes; the results of GNU diff 3.12 on 208 generated pairs |
