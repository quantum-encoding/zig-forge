# zraster

`zraster` is the pure-Zig 2D renderer for zigix's compositor and toolkit: solid
fill, source-over blit, coverage-mask blend, anti-aliased rounded rectangles and borders, cached
box shadows, nearest and bilinear scaling and clip rectangles over premultiplied ARGB8888, each
with a `@Vector` path and a bit-identical scalar reference; damage regions with buffer age; a two-buffer memory scanout; and the box-drawing and block-element cell primitives for
U+2500–U+259F.

The core is freestanding-safe: no OS calls, no `std.posix`, `std.fs` or libc, and every
allocation goes through an allocator the caller passes. `zig build freestanding` (part of
`zig build test`) generates code for every public operation on `x86_64-freestanding` and
`aarch64-freestanding`.

```sh
zig build test                          # unit, property and golden tests + freestanding check
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG + manifest); look at the PNGs
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig   # mutation tests (MUTATIONS.md)
python3 -I tools/gen_boxdraw.py > src/boxdraw_table.zig  # regenerate the box-drawing table
```

Builds and tests with Zig 0.16 and 0.17.

## Modules

| module | what |
|---|---|
| `color` | `Pixel` (premultiplied ARGB8888 as a little-endian `u32`, memory order B, G, R, A), `div255` (the exact `(x + 128 + ((x + 128) >> 8)) >> 8`), `over` (saturating, so a client pixel with colour above alpha cannot overflow), `scale`, `rgba` |
| `geom` | `Rect` with i64 edge arithmetic: any i32 rectangle, a client's included, intersects and translates without overflow. A result whose width or height does not fit an i32 loses what is more than 2^30 left of or above the origin |
| `surface` | `Surface`; `fromSlice` checks stride and length with overflow-checked arithmetic |
| `ops` | `fill`, `blit`, `maskBlend`, each `comptime impl: Impl` (`.simd` or `.scalar`), clipped to a clip rectangle and the surface |
| `shape` | `roundedRect`, `roundedBorder` (coverage `clamp(0.5 − d, 0, 1)` from the signed distance at the pixel centre: whole-pixel rectangles are crisp), `shadowMask` (separable Gaussian, 16.16 integer kernel summing to exactly 1; only the corners and edges are blurred, the middle is repeated) and `ShadowCache` (at most 16 masks and 256 MiB, or the newest alone, keyed by size, radius and sigma; least recently used out first) |
| `scale` | `scaleImage`, nearest and bilinear, 16.16 fixed point at pixel centres; clipping never moves the image |
| `region` | `Region`: at most 32 rectangles whose union covers everything added within 2^30 of the origin, inside the bounding box of what was added; exact while under capacity |
| `damage` | `History`: frame *t* into a buffer of age *n* repaints D*t* ∪ … ∪ D*t−n+1*; age 0, or older than the history, repaints everything |
| `scanout` | `MemoryScanout`: two buffers flipped on present; the shown buffer becomes age 1, the other ages by one; resize gives age 0 |
| `path` | `fill` (polygons with holes, by exact area) and `stroke` (lines with round ends), for icons |
| `boxdraw` | `render` / `draw` for U+2500–U+259F into a cell-sized coverage mask |
| `canvas` | `Canvas`: a surface plus clip, the API the compositor and toolkit draw through |

`zraster_testing` (`src/testing/harness.zig`, host-only, links libc) is the golden-frame
harness zfont and zui share: SHA-256 of the pixels against `goldens/manifest.txt` (embedded
at compile time), PNG dumps through `programs/zig-qrcode/src/png.zig`.

## Box drawing

`src/boxdraw_table.zig` is generated from the Unicode character names (UnicodeData.txt through
CPython's `unicodedata`): which arms each character has and at what weight, and which eighths
or quadrants each block fills. Light lines are an eighth of the cell's short side (at least one
logical pixel), heavy twice that, double two light strokes with a light gap; every band is
centred with the same integer rounding, so an arm leaving one cell meets its neighbour's
exactly. In a cell with no room for a dash and a gap each, a dashed line is whole. A single line crosses a double one's gap when it continues out the other side, stops at
the near stroke at a T, and reaches the far stroke to close a corner. Straight lines, dashes,
blocks and quadrants cover whole pixels; arcs and diagonals are anti-aliased.

## Tests

- **Unit** tests in each core file (exact rounding over the whole `div255` range, hostile
  rectangles, clipping, crisp edges, kernel sums, shadows against one blurred whole, cache eviction and its
  limit in bytes, every line in every cell from 3×3 to 40×40, buffer ages, box-drawing seams
  at seven cell sizes and three scales, joins, blocks).
- **Property** tests in `src/tests.zig`: `.simd` equals `.scalar` for every operation on random
  surfaces (invalid premultiplied pixels and hostile rectangles included); region coverage and
  exactness; buffer-age repaint equals full recomposition on the memory scanout across 12
  flipped frames on two alternating buffers with random damage and a resize at frame 6, 300
  seeds; and a control showing that repainting only the frame's own damage goes stale.
- **Goldens** at scales 1 and 2 in `goldens/`: `ops` (shadowed card, borders, 1-px rules,
  translucency, both scalers, a coverage gradient) and `boxdraw` (all 160 characters and joined
  frames).
- **Mutation** tests: `tools/mutate.py`, recorded in `MUTATIONS.md`.
