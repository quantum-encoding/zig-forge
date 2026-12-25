# Mutation tests

Each mutation breaks one rule in a copy of the sources, builds a Debug `zvideo` and runs the
committed files with the expectations of `zig build test` (libaom's frame MD5s, dav1d's output,
ffprobe's packet lists) until one check turns red. Every expected value comes from another
implementation. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [NAME_FILTER [ARGON_DIR]]
```

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 71 mutations, 71 red, none survived. The list was run in
parts: mutants that first survived were run again after the checks below were added.

4 are caught only by the Argon suite, which is not in the repository, so `zig build test` alone
misses them: `bits-ns`, `above-right`, `delta-q-clamp`, `segment-map-kept`.

What the first runs changed:

- `obu-operating-point` survived: nothing decoded a lower operating point. The test suite now
  checks all four points of `svc-L2T2-2`, with one and with all layers, against dav1d.
- `header-lr-unit-size` survived: no committed stream had 64-sample restoration units. A rav1e
  stream that has them was added.
- `mp4-sample-to-chunk` survived: every MP4 had one sample per chunk throughout. An MP4 with
  interleaved audio was added.
- `mp4-run-offset` survived this tool, which compared only sizes; it now decodes the payload too,
  as the test suite already did.
- An earlier `intra-recursive-round` changed only how negative sums round. Those are clipped to
  zero either way, so it was an equivalent mutant; it now changes the rounding of positive ones.

Defects the anchors found in this decoder, for the record:

- Argon: the DC sign category was taken after a coefficient is cut to 20 bits, so one that wraps
  to zero lost its sign for the contexts of later blocks. No libaom vector and no encoder stream
  noticed.
- Argon, and a bound worked out by hand: 10-bit compound predictions reach 36955 and did not fit
  the 16-bit buffer. `the largest possible 10-bit compound prediction fits` pins it.
- An SVT-AV1 screen content stream: intra block copy filters rows that are not decoded yet, which
  held uninitialised memory. Planes are now cleared.

| mutation | file | result | first red check |
|---|---|---|---|
| `bits-ns` | `src/av1/bits.zig` | red | Argon test8524.obu |
| `obu-operating-point` | `src/av1/obu.zig` | red | av1-1-b8-22-svc-L2T2-2.ivf |
| `header-superres-denominator` | `src/av1/header.zig` | red | 10bit-superres.ivf |
| `header-skip-mode-second` | `src/av1/header.zig` | red | svt-scm.ivf |
| `header-global-motion-ref` | `src/av1/header.zig` | red | screen.ivf |
| `header-lf-deltas-load` | `src/av1/header.zig` | red | svt-scm.ivf |
| `header-lr-unit-size` | `src/av1/header.zig` | red | rav1e-s4.ivf |
| `symbol-rate` | `src/av1/symbol.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `symbol-min-prob` | `src/av1/symbol.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `cdf-counter-reset` | `src/av1/cdf.zig` | red | svt-scm.ivf |
| `cdf-frame-end-tile` | `src/av1/decoder.zig` | red | tile-groups.ivf |
| `intra-edge-filter` | `src/av1/intra.zig` | red | av1-1-b8-01-size-18x34.ivf |
| `intra-edge-upsample` | `src/av1/intra.zig` | red | av1-1-b8-01-size-16x18.ivf |
| `intra-corner-filter` | `src/av1/intra.zig` | red | av1-1-b8-01-size-64x64.ivf |
| `intra-smooth-neighbour` | `src/av1/tile.zig` | red | av1-1-b8-01-size-196x224.ivf |
| `intra-cfl-round` | `src/av1/intra.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `intra-recursive-round` | `src/av1/intra.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `above-right` | `src/av1/tile.zig` | red | Argon test10051.obu |
| `palette-cache` | `src/av1/tile.zig` | red | screen.ivf |
| `palette-context` | `src/av1/tile.zig` | red | svt-scm.ivf |
| `transform-rect-scale` | `src/av1/transform.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `transform-row-shift` | `src/av1/transform.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `transform-flip` | `src/av1/transform.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `transform-wht` | `src/av1/transform.zig` | red | odd-1x1.ivf |
| `dequant-qm` | `src/av1/tile.zig` | red | 10bit-qm-restore.ivf |
| `dequant-shift` | `src/av1/tile.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `dequant-clamp` | `src/av1/tile.zig` | red | 10bit-qm-restore.ivf |
| `coef-golomb` | `src/av1/tile.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `coef-dc-category` | `src/av1/tile.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `coef-cumulative-level` | `src/av1/tile.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `segment-id-context` | `src/av1/tile.zig` | red | aq2.ivf |
| `delta-q-clamp` | `src/av1/tile.zig` | red | Argon test9404.obu |
| `delta-lf` | `src/av1/tile.zig` | red | deltaq-lf.ivf |
| `mv-stack-weight` | `src/av1/mvpred.zig` | red | av1-1-b8-01-size-198x224.ivf |
| `mv-stack-near-category` | `src/av1/mvpred.zig` | red | av1-1-b8-01-size-34x32.ivf |
| `mv-extra-sign-bias` | `src/av1/frame.zig` | red | 10bit-qm-restore.ivf |
| `mv-clamp` | `src/av1/mvpred.zig` | red | aq3-rt.ivf |
| `mv-temporal` | `src/av1/mvpred.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `motion-field-stamp` | `src/av1/mvpred.zig` | red | screen.ivf |
| `motion-field-offset` | `src/av1/mvpred.zig` | red | svt-scm.ivf |
| `saved-mv-limit` | `src/av1/mvpred.zig` | red | screen.ivf |
| `warp-sample-threshold` | `src/av1/mvpred.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `warp-shear` | `src/av1/inter.zig` | red | av1-1-b8-01-size-34x34.ivf |
| `warp-local-fit` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `scaled-reference` | `src/av1/inter.zig` | red | 10bit-superres.ivf |
| `obmc-limit` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `wedge-sign` | `src/av1/inter.zig` | red | slowest-move.ivf |
| `difference-weight` | `src/av1/inter.zig` | red | 10bit-qm-restore.ivf |
| `interintra-smooth` | `src/av1/inter.zig` | red | av1-1-b8-01-size-198x198.ivf |
| `distance-weights` | `src/av1/inter.zig` | red | slowest-move.ivf |
| `small-block-filter` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `deblock-chroma-size` | `src/av1/deblock.zig` | red | av1-1-b8-01-size-34x18.ivf |
| `deblock-flat2` | `src/av1/deblock.zig` | red | av1-1-b8-01-size-66x34.ivf |
| `deblock-previous-level` | `src/av1/deblock.zig` | red | screen.ivf |
| `cdef-variance` | `src/av1/cdef.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `cdef-edge` | `src/av1/cdef.zig` | red | av1-1-b8-01-size-200x200.ivf |
| `cdef-uv-damping` | `src/av1/cdef.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `superres-edge` | `src/av1/restore.zig` | red | 10bit-superres.ivf |
| `restore-stripe-rows` | `src/av1/restore.zig` | red | av1-1-b8-01-size-18x66.ivf |
| `restore-deblocked-rows` | `src/av1/restore.zig` | red | av1-1-b8-01-size-34x64.ivf |
| `restore-wiener-clip` | `src/av1/restore.zig` | red | av1-1-b8-01-size-18x66.ivf |
| `restore-box-weight` | `src/av1/restore.zig` | red | av1-1-b8-01-size-32x66.ivf |
| `grain-overlap` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `grain-random` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `grain-chroma-luma` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `grain-absent-plane` | `src/av1/grain.zig` | red | grain-13.ivf |
| `output-highest-layer` | `src/av1/decoder.zig` | red | av1-1-b8-22-svc-L2T2-2.ivf |
| `segment-map-kept` | `src/av1/decoder.zig` | red | Argon test5439.obu |
| `webm-cluster-time` | `src/container/webm.zig` | red | sample.live.webm |
| `mp4-sample-to-chunk` | `src/container/mp4.zig` | red | sample.audio.mp4 |
| `mp4-run-offset` | `src/container/mp4.zig` | red | sample.frag.mp4 |
