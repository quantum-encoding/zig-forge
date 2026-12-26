# Audit of zraster

26 December 2026, by a session that did not write the code. Zig 0.17.0 with the forge's patches,
x86_64 Linux.

## Read

All of `src`. zraster reads no files; rectangles, sizes and shadows reach it from the clients of
a compositor and from web pages.

## Found and mended

Each has a test that failed before, but the time of a shadow, which was measured.

| What | Mended |
|---|---|
| `Region`, `Rect.unionBounds`, `Rect.scaled`: a rectangle from the far left, united with one on the screen, was too wide for `i32` and lost its right end, the one on the screen | What is more than 2^30 left of or above the origin goes instead |
| `shadowMask` blurred the whole box: 1.9 s for 3840×2160 at sigma 64, 6.4 s for 16000×16000 at sigma 8 | Corners and edges are blurred and the middle repeated, the same bytes: 0.11 s and 0.08 s |
| `ShadowCache` kept 16 masks of up to 256 MiB each | 256 MiB in all, or the newest alone |
| `boxdraw`: dashed lines in cells 3 px wide or high: a panic; 4 px: nothing drawn | A whole line |

## Run

| What | Result |
|---|---|
| `zig build test`, empty caches, Zig 0.17.0-p2 and 0.16.0 | 86 of 86; the goldens are unchanged |
| 400 random shadows against the same blurred whole (in the tests) | the same bytes |
| All lines of box drawing in cells from 3×3 to 40×40 at 4 scales (in the tests) | each draws something, or `render` refuses it: the cell is under three strokes |
| `tools/mutate.py` | 34 of 34 noticed; see MUTATIONS.md |
| Tests of the programs that use zraster, with the code before and after | see below |
| `zig-lens --strict` | clean |

## The programs that use it

`zig build test` with main's zfont and zraster, and with these (Zig 0.17.0-p2):

| Program | before | after |
|---|---|---|
| zui | 42 of 42 | 42 of 42 |
| zcomp | 129 of 129 | 129 of 129 |
| zfiles_ui | 28 of 28 | 28 of 28 |
| zig_shape | 35 of 35 | 35 of 35 |
| zig_svg | 56 of 56 | 56 of 56 |
| zmonitor_ui | 12 of 12 | 12 of 12 |
| zplay | 33 of 33 | 33 of 33 |
| zterm_ui | 26 of 26 | 26 of 26 |
| zbrowse | 111 of 111 | 111 of 111 |
| graphics_lab | 16 of 16 | 16 of 16 |
| zwin | 6 of 11, 5 skipped on Linux | the same |

zbrowse failed once, while the machine was busy with other runs: one damaged page took 23 s, and
the test allows 20. Alone, the slowest takes 13.5 s with either code.

## Good to know

- In a cell under 8 px an eighth block (U+2581, U+258F, U+2594, U+2595) can come to nothing.
- A shadow's mask is as large as its box: one of 16000×16000 takes 245 MiB while it is used.

## Not run

There is no other implementation to compare with; the scalar path and the goldens stand for one.
macOS, Windows, and a real screen.
