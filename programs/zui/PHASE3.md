# zigix GUI Phase 3: the Layer 3 libraries

Progress checklist for Phase 3 of zigix's GUI roadmap (`docs/GUI_ROADMAP.md` in zigix-os;
requirements in `docs/GUI_SPEC.md` §3, §4.3). The four libraries live in `programs/`, each
with its own README, MUTATIONS.md and goldens.

## Checklist

- [x] **zraster** (§3.4, §4.3), `programs/zraster`, landed `8dbf3cf5`. Fill, source-over
      blit, coverage-mask blend, anti-aliased rounded rectangles and borders, cached box
      shadows, nearest and bilinear scaling, clip rectangles; `@Vector` and scalar paths
      bit-identical (property-tested); exact `div255`. Box-drawing and block-element cell
      primitives for U+2500–U+259F, the table generated from the Unicode names.
- [x] **Damage with buffer age** (§3.3, §3.7), in zraster (`region`, `damage`, `scanout`):
      repainting from buffer age equals a full recomposition across 12 flipped frames on two
      alternating buffers with random damage and a resize at frame 6, for 300 seeds; a control
      shows that repainting only the frame's own damage goes stale.
- [x] **zfont** (§3.5), `programs/zfont`, landed `3f178e64`. The TrueType reader ported from
      zig_pdf_engine and hardened; exact-area coverage rasterizer; A8 shelf atlas with LRU
      pages; UTF-8, advances and `kern`, wrapping, zig_tui's Unicode 17 widths (imported).
      Inter 4.1 and JetBrains Mono 2.304 (SIL OFL 1.1), checked at compile time to be static
      `glyf` instances. Anchored to CoreText; fuzzed.
- [x] **zwp** (§3.2), `programs/zwp`, landed `ebd6cd43`. Messages, codec, every validation rule
      with a rejection test, sessions, a transport interface with an in-memory fake; round-trip
      and never-crash properties; fuzzed.
- [x] **zui** (§3.6), `programs/zui`. Widget tree, box layout, focus and pointer capture,
      overlays, damage-driven redraw; label, button, text field, list, scroll view, menu,
      dialog; the zinc theme from TOML with a scale factor.
- [x] **The headless harness** (§3.7): `zraster_testing` (golden frames as a SHA-256 of the
      pixels in `goldens/manifest.txt`, embedded at compile time, plus PNG dumps through
      zig-qrcode's `png.zig`, rewritten only by `-Dupdate-goldens=true`), the memory scanout
      backend, property, fuzz and mutation tests, all in `zig build test`.

Every library: `zig build test` green with Zig 0.16.0 and 0.17.0 (patched); `zig build
freestanding` (part of `test`) generates code for x86_64- and aarch64-freestanding;
`zig-lens --strict` 0 gating findings.

## Tests

| library | tests (0.16 = 0.17) | property | fuzz | goldens (scales 1 and 2) | mutations |
|---|---|---|---|---|---|
| zraster | 81 | SIMD = scalar for every operation; region coverage and exactness; buffer age over flips | — | `ops`, `boxdraw` | 28 of 28 red |
| zfont | 37 | atlas packing through evictions; UTF-8 progress | `std.testing.fuzz` target; seeded corruption of the real fonts and random buffers | `text` | 26 of 26 red |
| zwp | 62 | round trips (40,000 messages); 120,000 random and mutated datagrams never crash | `std.testing.fuzz` target | — | 40 of 40 red |
| zui | 40 | layout fills exactly; edits stay well-formed; damage-driven repaint = full repaint under random input at scales 1 and 2 | — | `window`, `menu`, `dialog` | 26 of 26 red |

Zig's fuzzer works with Zig 0.17 on this Mac (`zig build test --fuzz`): zwp 3.4 million runs,
zfont 348,788 runs, no failure. With 0.16 the test runner does not compile in fuzz mode.

## Departures and choices (recorded as GUI_SPEC notes)

- zwp adds `buffer_destroy`, a `selection` event and `protocol_error`; fixes open choices
  (raise serial, clipboard pipe direction, header serial, `AR24`/`XR24`, 24.8 pointer
  coordinates, title rules); enforces window and buffer counts only.
- The bundled fonts kern only in GPOS: with them `kern` changes nothing in version 1.
- The atlas evicts whole pages, least recently used.
- A widget damages its bounds plus a declared overflow (shadows, focus rings).
- Phase 3 has no PNG decoder; its fuzzing belongs with its extraction in Phase 6.

## What Phase 4 (zcomp) takes from here

- **zraster**: `Surface.fromSlice` over a client's mapped buffer (sizes checked), `ops.blit` with
  `.over` (saturating, so hostile pixels are safe), `Region` for per-window and per-frame damage
  (hostile rectangles saturate), `damage.History` with the scanout's buffer age, `Canvas` for the
  compositor's own chrome, `MemoryScanout` as the reference the `gpu` backend must match (shown
  buffer age 1, the other ages by one, resize gives 0), and the region's at most 32 rectangles
  for `GPU_PRESENT`.
- **zwp**: `ServerSession` per client; the adapter supplies SEQPACKET + SCM_RIGHTS, the memfd
  size for `validateBufferLayout` and the `F_SEAL_SHRINK` check; zcomp adds the mapped-bytes
  and message-rate limits, the scene tree, focus and z-order, and the clipboard serial rules.
- **zfont / zui**: the greeter, panel and demo clients; zui's `Ui.paint` returns the damage a
  client sends as zwp `damage` before `commit`.
