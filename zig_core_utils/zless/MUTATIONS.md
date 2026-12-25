# Mutation tests

Each mutation breaks one rule in a copy of the source. Those in the module run its tests;
those in `main.zig` run `test/behaviour.py`. Run again, on Linux, with:

    python3 tools/mutate.py ~/.local/zig-0.17.0-p2/zig

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 33 mutations, 33 red.

The first run caught 22 of 34. What the others led to:

- Two conditions changed nothing when broken and are gone from the source: a second check
  for the end of the text while moving, and the end of a match while marking.
- Few recorded sessions showed what a search found. Now at least half do, and the module
  has tests of its own with the lines less goes to.
- New tests: a file written anew that is longer than one block, the values of unknown
  options in `LESS`, the end of a file in /proc, a key after an interrupt, and a resize
  within a folded line.

| mutation | result | tests red |
|---|---|---|
| `line-start`: a long line begins at another place when reached from its end | red | lines are the same from both sides, also where there is no newline for long |
| `line-end`: a line is cut in two at each multiple | red | lines are the same from both sides, also where there is no newline for long |
| `stale-block`: what came through the pipe later is not seen | red | a pipe is read no further than the screen needs |
| `line-count`: lines after the place are counted as well | red | the screens of less 710 in 60 sessions; searches go where those of less go |
| `numbered`: the line after the one wanted is found | red | the screens of less 710 in 60 sessions; searches go where those of less go; lines are the same from both sides, also where there is no newline for long |
| `escape`: escape characters are sent as they are | red | the screens of less 710 in 60 sessions; characters that cannot be shown; any text and any keys draw within the screen, with harmless sequences only |
| `control`: control characters are sent as they are | red | the screens of less 710 in 60 sessions; characters that cannot be shown |
| `direction`: characters that turn the direction of writing are sent | red | characters that cannot be shown |
| `bad-byte`: bytes that are no character are sent | red | the screens of less 710 in 60 sessions; characters that cannot be shown |
| `colour-only`: other sequences count as colours | red | colours are kept until they are reset, and carried to the next row |
| `colour-reset`: a reset keeps the colours before it | red | the screens of less 710 in 60 sessions; colours are kept until they are reset, and carried to the next row |
| `colour-zero`: a zero within a colour counts as a reset | red | colours are kept until they are reset, and carried to the next row |
| `tab-stop`: a tab is always a full stop wide | red | the screens of less 710 in 60 sessions; characters that cannot be shown |
| `strike-bold`: bold by overstriking is underlined | red | the screens of less 710 in 60 sessions; characters that cannot be shown |
| `wrap`: rows are one column short | red | the screens of less 710 in 60 sessions; colours are kept until they are reset, and carried to the next row |
| `row-style`: colours end with the row | red | colours are kept until they are reset, and carried to the next row |
| `clear-after`: what was in a row before stays | red | the screens of less 710 in 60 sessions |
| `half`: half a screen is less | red | the screens of less 710 in 60 sessions; searches go where those of less go |
| `go-end`: the end is a row too high | red | the screens of less 710 in 60 sessions; searches go where those of less go |
| `search-next`: searching again finds the same line | red | the screens of less 710 in 60 sessions; searches go where those of less go |
| `search-back`: a search backwards goes forwards | red | the screens of less 710 in 60 sessions; searches go where those of less go |
| `invert`: ! before a pattern has no effect | red | searches go where those of less go |
| `highlight`: one character too many is marked | red | the screens of less 710 in 60 sessions |
| `safe-name`: a file's name is sent as it is | red | any text and any keys draw within the screen, with harmless sequences only |
| `pending`: a key that was interrupted spoils the next one | red | after an interrupt the next key is taken for itself |
| `resize-place`: a resize goes back to the beginning of the line | red | a resize keeps the text at the top |
| `narrow`: numbers are written past the edge of a narrow screen | red | any text and any keys draw within the screen, with harmless sequences only |
| `restore`: a signal leaves the terminal without echo | red | stopped, it gives the terminal back |
| `leave`: the other screen stays | red | the other screen is left after q |
| `shrink`: a file that was written anew shows its old text | red | nothing is left of what it was |
| `lone-interrupt`: waiting for a pipe cannot be interrupted | red | waiting for the end can be interrupted |
| `environment`: the value of an unknown option in LESS counts as options | red | nor the values of options it does not have |
| `proc`: files in /proc are empty | red | and its end |
