# Mutation tests

Each mutation breaks one rule in a copy of the sources, builds a Debug `zvideo` and runs the
committed files with the expectations of `zig build test` (libaom's frame MD5s, dav1d's output,
ffprobe's packet lists) until one check turns red. Every expected value comes from another
implementation. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [NAME_FILTER [ARGON_DIR]]
```

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 124 mutations, all red. The list was run in
parts: mutants that first survived were run again after the checks below were added.

6 are caught only by the Argon suite, which is not in the repository, so `zig build test` alone
misses them: `bits-ns`, `header-lf-deltas-load`, `above-right`, `delta-q-clamp`, `segment-map-kept`,
`audit-golomb`.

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

The 53 `audit-*` mutations were written by the audit of 25 Dec 2026, not by the author of the code.
They run `zig build test-state` first. What they changed:

- Most of the rules a damaged stream can break had no test. `testdata/refused` has a stream for each,
  chosen so that libaom refuses its last unit and the mutated decoder does not.
- `audit-forget-all`, `audit-unit-delimiter`, `audit-queue-front`, `audit-queue-once` and the two size
  limits survived until `state_tests.zig` looked at the slots, the queue and the limits themselves.
- "An empty tile is accepted" was dropped: such a tile runs out of data at once, so nothing changes.

| mutation | file | result | first red check |
|---|---|---|---|
| `header-skip-mode-second` | `src/av1/header.zig` | red | svt-scm.ivf |
| `header-global-motion-ref` | `src/av1/header.zig` | red | mono.ivf |
| `header-superres-denominator` | `src/av1/header.zig` | red | 10bit-superres.ivf |
| `symbol-rate` | `src/av1/symbol.zig` | red | sample.live.webm |
| `symbol-min-prob` | `src/av1/symbol.zig` | red | sample.live.webm |
| `cdf-counter-reset` | `src/av1/cdf.zig` | red | sample.live.webm |
| `intra-edge-filter` | `src/av1/intra.zig` | red | av1-1-b8-01-size-18x34.ivf |
| `intra-edge-upsample` | `src/av1/intra.zig` | red | av1-1-b8-01-size-16x18.ivf |
| `cdf-frame-end-tile` | `src/av1/decoder.zig` | red | tiles-nonuniform.ivf |
| `intra-corner-filter` | `src/av1/intra.zig` | red | av1-1-b8-01-size-64x64.ivf |
| `intra-smooth-neighbour` | `src/av1/tile.zig` | red | av1-1-b8-01-size-196x224.ivf |
| `intra-cfl-round` | `src/av1/intra.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `intra-recursive-round` | `src/av1/intra.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `header-lr-unit-size` | `src/av1/header.zig` | red | rav1e-s4.ivf |
| `palette-cache` | `src/av1/tile.zig` | red | sample.live.webm |
| `palette-context` | `src/av1/tile.zig` | red | sample.live.webm |
| `transform-rect-scale` | `src/av1/transform.zig` | red | sample.live.webm |
| `transform-row-shift` | `src/av1/transform.zig` | red | sample.live.webm |
| `transform-flip` | `src/av1/transform.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `dequant-qm` | `src/av1/tile.zig` | red | 10bit-qm-restore.ivf |
| `bits-ns` | `src/av1/bits.zig` | red | Argon test8524.obu |
| `transform-wht` | `src/av1/transform.zig` | red | odd-1x1.ivf |
| `obu-operating-point` | `src/av1/obu.zig` | red | av1-1-b8-22-svc-L2T2-2.ivf |
| `header-lf-deltas-load` | `src/av1/header.zig` | red | Argon test6641.obu |
| `coef-golomb` | `src/av1/tile.zig` | red | sample.live.webm |
| `coef-cumulative-level` | `src/av1/tile.zig` | red | sample.live.webm |
| `dequant-shift` | `src/av1/tile.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `coef-dc-category` | `src/av1/tile.zig` | red | av1-1-b8-01-size-18x16.ivf |
| `dequant-clamp` | `src/av1/tile.zig` | red | 10bit-qm-restore.ivf |
| `mv-stack-weight` | `src/av1/mvpred.zig` | red | av1-1-b8-01-size-198x224.ivf |
| `mv-stack-near-category` | `src/av1/mvpred.zig` | red | av1-1-b8-01-size-34x32.ivf |
| `segment-id-context` | `src/av1/tile.zig` | red | aq2.ivf |
| `delta-lf` | `src/av1/tile.zig` | red | deltaq-lf.ivf |
| `mv-temporal` | `src/av1/mvpred.zig` | red | sample.live.webm |
| `mv-extra-sign-bias` | `src/av1/frame.zig` | red | 10bit-qm-restore.ivf |
| `motion-field-stamp` | `src/av1/mvpred.zig` | red | screen.ivf |
| `motion-field-offset` | `src/av1/mvpred.zig` | red | svt-scm.ivf |
| `saved-mv-limit` | `src/av1/mvpred.zig` | red | screen.ivf |
| `warp-sample-threshold` | `src/av1/mvpred.zig` | red | av1-1-b8-00-quantizer-63.ivf |
| `warp-shear` | `src/av1/inter.zig` | red | av1-1-b8-01-size-34x34.ivf |
| `mv-clamp` | `src/av1/mvpred.zig` | red | aq3-rt.ivf |
| `warp-local-fit` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `obmc-limit` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `above-right` | `src/av1/tile.zig` | red | Argon test10051.obu |
| `small-block-filter` | `src/av1/inter.zig` | red | sample.live.webm |
| `interintra-smooth` | `src/av1/inter.zig` | red | av1-1-b8-01-size-198x198.ivf |
| `deblock-chroma-size` | `src/av1/deblock.zig` | red | sample.live.webm |
| `deblock-flat2` | `src/av1/deblock.zig` | red | sample.live.webm |
| `difference-weight` | `src/av1/inter.zig` | red | 10bit-qm-restore.ivf |
| `scaled-reference` | `src/av1/inter.zig` | red | 10bit-superres.ivf |
| `cdef-variance` | `src/av1/cdef.zig` | red | sample.live.webm |
| `cdef-edge` | `src/av1/cdef.zig` | red | sample.live.webm |
| `cdef-uv-damping` | `src/av1/cdef.zig` | red | sample.live.webm |
| `restore-stripe-rows` | `src/av1/restore.zig` | red | sample.live.webm |
| `restore-deblocked-rows` | `src/av1/restore.zig` | red | sample.live.webm |
| `deblock-previous-level` | `src/av1/deblock.zig` | red | screen.ivf |
| `restore-box-weight` | `src/av1/restore.zig` | red | sample.live.webm |
| `restore-wiener-clip` | `src/av1/restore.zig` | red | av1-1-b8-01-size-18x66.ivf |
| `wedge-sign` | `src/av1/inter.zig` | red | slowest-move.ivf |
| `distance-weights` | `src/av1/inter.zig` | red | slowest-move.ivf |
| `superres-edge` | `src/av1/restore.zig` | red | 10bit-superres.ivf |
| `delta-q-clamp` | `src/av1/tile.zig` | red | Argon test9404.obu |
| `grain-overlap` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `webm-cluster-time` | `src/container/webm.zig` | red | sample.live.webm |
| `grain-random` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `grain-chroma-luma` | `src/av1/grain.zig` | red | grain-denoise.ivf |
| `mp4-run-offset` | `src/container/mp4.zig` | red | sample.frag.mp4 |
| `mp4-sample-to-chunk` | `src/container/mp4.zig` | red | sample.audio.mp4 |
| `grain-absent-plane` | `src/av1/grain.zig` | red | grain-13.ivf |
| `output-highest-layer` | `src/av1/decoder.zig` | red | av1-1-b8-22-svc-L2T2-2.ivf |
| `segment-map-kept` | `src/av1/decoder.zig` | red | Argon test5439.obu |
| `audit-alignment-bits` | `src/av1/bits.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-trailing-zeros` | `src/av1/bits.zig` | red | test-state: headers must end with their trailing bit |
| `audit-trailing-sequence` | `src/av1/header.zig` | red | test-state: headers must end with their trailing bit |
| `audit-trailing-one` | `src/av1/bits.zig` | red | test-state: headers must end with their trailing bit |
| `audit-trailing-frame` | `src/av1/decoder.zig` | red | test-state: headers must end with their trailing bit |
| `audit-reduced-still` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-profile` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-frame-id-length` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-existing-id` | `src/av1/header.zig` | red | test-state: a frame shown by its id must have that id |
| `audit-existing-showable` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-frame-size-max` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-ref-id` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-ref-valid` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-ref-ratio-up` | `src/av1/header.zig` | red | test-state: a reference is at most twice as large and at least a sixteenth as large |
| `audit-ref-ratio-down` | `src/av1/header.zig` | red | test-state: a reference is at most twice as large and at least a sixteenth as large |
| `audit-short-signaling` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-context-tile` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-grain-order` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-overrun` | `src/av1/tile.zig` | red | test-state: after a frame that fails, a picture is right or it is refused |
| `audit-grain-pair` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-overrun-late` | `src/av1/tile.zig` | red | test-state: a tile that has run out of data stops at the next superblock |
| `audit-overrun-slack` | `src/av1/symbol.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-grain-ref` | `src/av1/header.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-segment-id` | `src/av1/tile.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-tile-order` | `src/av1/decoder.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-intrabc` | `src/av1/tile.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-open-frame` | `src/av1/decoder.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-existing-in-frame` | `src/av1/decoder.zig` | red | test-state: a frame OBU must hold a frame of its own |
| `audit-new-sequence` | `src/av1/decoder.zig` | red | test-state: a new sequence leaves no picture of the old one behind |
| `audit-frame-after-header` | `src/av1/decoder.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-same-sequence` | `src/av1/decoder.zig` | red | test-state: repeating the sequence header changes nothing |
| `audit-golomb` | `src/av1/tile.zig` | red | Argon test6312.obu |
| `audit-failed-slots` | `src/av1/decoder.zig` | red | test-state: after a frame that fails, a picture is right or it is refused |
| `audit-forget-all` | `src/av1/decoder.zig` | red | test-state: after a frame that fails, a picture is right or it is refused |
| `audit-layers-unscalable` | `src/av1/decoder.zig` | red | test-state: many pictures in one temporal unit come out in order |
| `audit-unit-delimiter` | `src/av1/decoder.zig` | red | test-state: a temporal delimiter ends a unit even inside one packet |
| `audit-queue-front` | `src/av1/decoder.zig` | red | test-state: the queue holds only pictures nobody took |
| `audit-lost-size-limit` | `src/av1/decoder.zig` | red | test-state: a lost reference larger than the limit is refused |
| `audit-size-limit` | `src/av1/decoder.zig` | red | test-state: a frame refused for its size empties the slots it was to fill |
| `audit-whole-row` | `src/av1/inter.zig` | red | sample.live.webm |
| `audit-whole-column` | `src/av1/inter.zig` | red | sample.live.webm |
| `audit-whole-round` | `src/av1/inter.zig` | red | sample.live.webm |
| `audit-warp-round` | `src/av1/inter.zig` | red | av1-1-b8-01-size-18x18.ivf |
| `audit-queue-limit` | `src/av1/decoder.zig` | red | test-state: pictures that wait are bounded, each counted once |
| `audit-queue-padding` | `src/av1/decoder.zig` | red | test-state: pictures that wait are bounded, each counted once |
| `audit-blend-round` | `src/av1/inter.zig` | red | screen.ivf |
| `audit-blend-weights` | `src/av1/inter.zig` | red | slowest-move.ivf |
| `audit-queue-taken` | `src/av1/decoder.zig` | red | test-state: pictures that wait are bounded, each counted once |
| `audit-refused-slots` | `src/av1/decoder.zig` | red | test-state: pictures that wait are bounded, each counted once |
| `audit-key-shown-twice` | `src/av1/decoder.zig` | red | test-state: streams that libaom refuses are refused, at the same unit |
| `audit-queue-once` | `src/av1/decoder.zig` | red | test-state: many pictures in one temporal unit come out in order |
| `audit-superres-same` | `src/av1/header.zig` | red | superres-narrow14.ivf |
| `audit-superres-narrow` | `src/av1/header.zig` | red | superres-narrow14.ivf |
