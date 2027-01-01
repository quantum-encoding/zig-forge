# Mutation tests

Each mutation breaks one thing in the source, runs the whole suite (`zig build test`), and
records what turned red; the file is restored after each run. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig      # from programs/zig_tui, clean tree
```

Recorded 15 Dec 2026 with Zig 0.17.0 (patched forge toolchain), at the commit that adds
this file. "Goldens that differ" are golden screens whose comparison failed (the golden is
named in the failure); "golden tests red" counts every golden test that failed, which also
includes failures caught by the per-frame check (each frame must reach the VT whole) before
or after the comparison.

The three classes the v1 witness asks for each turn a golden red:

- **width** (`width-wide-as-narrow`, `width-marks-take-a-cell`): `wide_edge`, `approval_prompt`,
  `tier_prompt_rw` (the card text holds `⚠️`, whose U+FE0F becomes a column).
- **diff** (`diff-wide-advance`, `diff-last-column`): `wide_edge`, and 13 goldens for the last
  column.
- **escape timeout** (`escape-never-resolves`, `escape-timeout-zero`, `escape-sequence-as-alt`):
  `cancel_done` (Esc never cancels), `cancel_holding` (an arrow key split across two reads
  cancels the turn, or ESC [ never starts a sequence).

`diff-erase-tail-style` (erase-to-end-of-line in whatever background the terminal is in) is
caught by the renderer property only: no golden screen erases a line tail right after a
cell with a background colour. That is a gap in the goldens, not in the suite.

| mutation | file | result | goldens that differ | golden tests red | other tests red |
|---|---|---|---|---|---|
| `width-wide-as-narrow`: width: East Asian Wide/Fullwidth characters count as one column | `src/core/width.zig` | red | wide_edge | 1: wide characters and emoji at the right edge | 7: layout soft-wraps without splitting a wide character; set keeps wide pairs whole from either side; audit: emoji and ideographic space are wide (EAW 1F600..1F64F W, 3000 F); charWidth; width: East_Asian_Width W and F are two columns; width: stringWidth; renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs) |
| `width-marks-take-a-cell`: width: combining marks take a column instead of none | `src/core/width.zig` | red | approval_prompt, tier_prompt_rw | 3: approval card, allowed; switching the tier to auto mid-turn answers the waiting card; wide characters and emoji at the right edge | 6: writeStr attaches combining marks and drops controls and format characters; audit: Hebrew point and zero width joiner take no cell (gc Mn 05B0, Cf 200D); charWidth; width: combining and format characters take no column; width: stringWidth; renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs) |
| `diff-wide-advance`: diff: cursor tracking advances one column after a wide character | `src/render/renderer.zig` | red | wide_edge | 1: wide characters and emoji at the right edge | 1: renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs) |
| `diff-last-column`: diff: changes in the last column are never sent | `src/render/renderer.zig` | red | approval_denied, approval_prompt, builtins_tour, footer_usage_cache, picker_open, prose_code_done, resize_wide, steer_folded, thinking_done, tier_prompt_rw, tool_done, tool_error, wide_edge | 13: a read_file tool card with its result; approval card, allowed; approval card, denied; builtins tour, run_command cards in argv and pipeline form; footer numbers come from the usage_cache recording; prose and a fenced code block stream in; resizing in the middle of a stream leaves no torn or stale cells; switching the tier to auto mid-turn answers the waiting card; the session picker lists sessions and resumes the chosen one; thinking streams, then the answer; the footer shows the recorded usage; tool errors and an unknown tool; typing while the agent works steers the next iteration; wide characters and emoji at the right edge | 3: interject cuts the stream and folds the text in now; steer typed into a turn that then ends comes back to the composer; renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs) |
| `diff-erase-tail-style`: diff: the erase-to-end-of-line keeps whatever background the terminal is in | `src/render/renderer.zig` | red | none | 0: - | 1: renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs) |
| `escape-never-resolves`: escape timeout: a lone ESC is held forever (never the Escape key) | `src/input/parser.zig` | red | cancel_done | 1: Esc cancels the running turn after the escape timeout | 1: a lone ESC is held until timeout, then it is the Escape key |
| `escape-timeout-zero`: escape timeout: 0 ms, so an arrow key split across reads becomes Esc + text | `src/input/parser.zig` | red | cancel_holding | 1: Esc cancels the running turn after the escape timeout | 0: - |
| `escape-sequence-as-alt`: escape vs sequence: ESC [ is always Alt+[, never the start of a sequence | `src/input/parser.zig` | red | cancel_holding | 2: Esc cancels the running turn after the escape timeout; switching the tier to auto mid-turn answers the waiting card | 11: CSI r;c R is a cursor report only when one was asked for; DECRPM answer for synchronized output (CSI ? 2026 ; 2 $ y); ESC CR is Alt+Enter; CSI 13;2u is Shift+Enter; ESC followed by a byte before the timeout is a sequence, after it is two keys; ESC inside a CSI abandons it and starts over; Parser CSI oversized parameter saturates instead of overflowing; Parser escape sequences; a long paste is delivered in pieces cut on UTF-8 boundaries; audit: a newline inside a bracketed paste is not an Enter key; audit: modifiers on arrow keys (CSI 1;5A is Ctrl+Up); bracketed paste arrives as paste text, end marker removed, partial marker kept |

Start screen (`src/agent/splash.zig`), 1 Jan 2027: `splash-hole-filled`, `splash-never-rests` and
`splash-no-color-ignored` are each killed by the unit tests in that file.
