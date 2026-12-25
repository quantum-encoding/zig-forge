# Audit of zig_video

25 Dec 2026, by an agent that did not write the code. Started from commit `27b3283e`; the changes
below are in the commits that brought this file. Zig 0.17.0 with the forge's patch, x86_64 Linux.

## Verdict

Promote, for exactly this scope: decoding AV1 Main profile (4:2:0 and monochrome, 8 and 10 bits) from
IVF, WebM/Matroska, MP4 and OBU files held in memory, on untrusted input, with `max_frame_samples` and
`max_queued_samples` set to what the caller can afford. Not in scope: 4:4:4, 4:2:2 and 12-bit streams,
`color.toRgb8` for HDR, and what the README lists as not supported.

## What was checked

| what | how | result |
|---|---|---|
| Anchors | libaom's vectors and the Argon suite fetched again, hashes compared; the committed streams decoded again by dav1d 1.5.5 | identical; 55 of 55 |
| README numbers | run on the original source and on the changed one | as claimed; counts that depend on the files chosen are replaced by the ones run here |
| Argon, profile 0 | all four sets, all layers | 889 of 889 |
| Argon, profile 1 | all four sets, outside the scope | 855 of 855 |
| libaom's vectors | every frame's MD5 | 242 of 242, 611 of 611 frames |
| Source | read whole against the specification's syntax, semantics and decoding process | see below |
| Against dav1d | damaged and whole streams, both decoders unit by unit, every plane compared | 153,999 units of damaged streams: 117,472 equal, 27,504 refused by both, 8,907 only here, 22 only by dav1d, 94 different. No undamaged stream differs |
| Against libaom | units one decoder refuses and the other takes, sorted by reason with an instrumented copy | every refusal here is a rule of the specification |
| Memory safety | ReleaseFast, an unreadable page after every buffer and input, new memory filled with 0x00 and then 0xff | 29,524 damaged streams on the final source, 97,595 just before the last change: no fault, no difference |
| Fuzzing | the package's own fuzzer, eight new seeds, ReleaseSafe | 251,209 cases, no crash |
| Mutations | 53 new ones beside the author's 71 | 124 of 124 red (`MUTATIONS.md`) |
| `zig build test` from an empty cache | | 34 of 34 tests |
| `zig-lens --strict` | | clean |

The differences from dav1d all come from damaged streams, and in every one looked at the stream breaks
a requirement of the specification (value ranges in transforms, coefficients out of range, data running
out, a reference that was never sent). One kind is a difference in dav1d 1.5.5: with super-resolution
signalled at a scale that leaves the width as it is, it reads loop restoration parameters for a lossless
frame, where the specification has none.

The 1,012 Argon streams of profile 2 were run on the original source only.

## What changed

Each has a test that fails without it.

- A new sequence header empties the reference slots; a repeated one does not.
- A frame that fails, or is refused for its size, empties the slots it was to fill.
- Pictures that wait for `next` are bounded by `max_queued_samples`, and taking them costs the same
  however many wait.
- With one spatial layer every shown frame of a temporal unit comes out, as the specification has it.
- Header OBUs must end with their trailing bit, and a frame OBU must hold a frame.
- A tile that has run out of data stops at the next superblock.
- An MP4 fragment that does not say where the data of its second track starts is refused.
- Super-resolution narrows no frame below 16 samples, as in libaom and dav1d. The specification does not
  say so, but streams from libaom's encoder depend on it.
- Warped motion, whole-sample motion and blending use vectors, with the same output: 5.6 times as
  fast on a clip that zooms and rotates, 1.1 times on one that does not.

## What was not checked

- The padding bits that end a tile are not checked by the decoder; dav1d does not either, by default.
- Metadata OBUs are skipped, so their contents are not checked.
- arm64: only `src/tests.zig` and `src/state_tests.zig` were run there (26 of 26, macOS); the rest was
  x86_64 only. 32-bit targets were not run, and the freestanding builds were only compiled.
- 11 of the streams `tools/cross_check.py` can make, which are not in the repository.
- `IoExecutor` under a thread sanitizer. Results with one and several threads agree in the tests.
