# Audit of zfont

26 December 2026, by a session that did not write the code. Zig 0.17.0 with the forge's patches,
x86_64 Linux.

## Read

All of `src`, asking what a font or a text from a stranger can do: read past the end, loop, crash
the program that draws, or cost more time and memory than its length allows.

## Found and mended

Each has a test that failed before.

| What | Mended |
|---|---|
| `layout`: a long text, or a font with wide advances at a large size, took the pen past `i32`: a panic | The pen stays at the last pixel |
| `wrap` measured the whole line again for each word: 18 s for 80 KB when the advances are 0 | Only what is new is measured |
| `Atlas`: emptying a page searched all glyphs for each 64 dropped: 10 s for a page of 2048 px full of tiny ones | Each page lists its glyphs |
| `Atlas`: glyphs without a picture were remembered for ever: 76 MiB for 3,000,000 | At most 4096 |
| `Atlas.put` crashed when memory ran out at the wrong moment | The error is returned and nothing has changed |
| `GlyphCache`: all sizes over 1024 px shared a key, so the first one's picture was shown for the others | Each has its own |

Added at the reader's request: `raster.Cut`, a finer cut of curves. The default, and so every
picture, is as before; the README says how exact each is.

## Run

| What | Result |
|---|---|
| `zig build test`, empty caches, Zig 0.17.0-p2 and 0.16.0 | 46 of 46; the goldens are unchanged |
| `tools/judge.py` with the code before, 2,127 fonts and 2.28 million glyphs, against fontTools 4.38 and FreeType 2.12.1 | characters, metrics, points and contours: no difference |
| The same after, 1,202 fonts and 1,417,533 glyphs, with each cut | the same; pixels as in the README |
| Glyphs more than 12 of 255 apart with the fine cut, in 60 of those fonts | 2,624, and in all of them the contours, drawn one by one and added, give zfont's picture: they overlap |
| 43,270,830 damaged fonts, 22,481,573 of them opened, 438,694,585 glyphs drawn | no crash; the slowest font took 0.1 s for 40 glyphs |
| `tools/mutate.py` | 35 of 35 noticed; see MUTATIONS.md |
| Tests of the programs that use zfont, with the code before and after | see below |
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

- Compound glyphs with SCALED_COMPONENT_OFFSET: the offset goes through the matrix; FreeType
  uses the lengths of its columns. No font of the 2,127 shows the difference.
- A glyph whose `loca` entry runs past `glyf` is refused; FreeType shortens it.
- `OTTO`, CFF and variable outlines are refused or not applied, as the README says.

## Not run

macOS and Windows; fonts of other makers than those in Debian's packages.
