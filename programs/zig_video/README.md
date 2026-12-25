# zig_video

`zig_video` decodes AV1 video, Main profile (4:2:0 and monochrome, 8 and 10 bits per sample),
from IVF, WebM/Matroska, MP4 and raw OBU files. It is a decoder only: it never encodes or writes
AV1. Pure Zig, no C, no dependencies.

The core allocates only through the caller's allocator, does no I/O and has no threads of its
own; it compiles for freestanding x86_64 and aarch64. `IoExecutor` runs its jobs on a `std.Io`'s
threads where there is an operating system.

```zig
var demux = try zig_video.container.Demuxer.init(file_bytes);
var dec = zig_video.Decoder.init(gpa, .{});
defer dec.deinit();
while (try demux.next()) |packet| {
    switch (packet.format) {
        .low_overhead => try dec.decode(packet.data),
        .annex_b => try dec.decodeAnnexB(packet.data),
    }
    while (try dec.next()) |picture| {
        // picture.planes[0..3], one u16 per sample; valid until the next call of next()
    }
}
```

`Options` holds the limits and choices: the largest frame (`max_frame_samples`), how much may wait
for `next` (`max_queued_samples`), the operating point, all spatial layers or only the highest, film
grain on or off, and the executor. With one spatial layer every shown frame comes out, also when a
temporal unit has more than one; with several, the highest layer of each unit does, or a lower one
if nothing follows it.
`color.toRgb8` converts a picture to 8-bit RGB; `writers` writes PNG and Y4M.

```sh
zig build                         # zig-out/bin/zvideo
zvideo png FILE PREFIX            # PREFIX0001.png, ...
zvideo y4m FILE OUT               # "-" for standard output
zvideo md5|yuv|time|headers|packets FILE
zig build test                    # everything below that is marked "in zig build test"
zig build test-state              # only the decoder's behaviour over damaged and unusual streams
zig build fuzz                    # zig-out/bin/fuzz SECONDS SEED testdata/libaom testdata/cross
```

## What was run

Decoding is compared by MD5 with decoders and vectors this project did not write. All of it
passes; counts are exact.

| anchor | result | where |
|---|---|---|
| libaom v3.15.3 test vectors `av1-1-b8-*`, `av1-1-b10-*` (every vector in its list), per-frame `.md5` | 242 of 242 vectors, 611 of 611 frames | `tools/fetch_vectors.sh`, `tools/conformance.py`; 125 vectors (334 frames) in `zig build test` |
| Argon conformance suite, profile 0, `md5_ref` of each stream's whole output, all layers | 889 of 889: core 764, core_special 55, not_annexb 15, not_annexb_special 55 | `tools/argon.py` |
| streams from libaom, SVT-AV1 and rav1e with options the vectors lack, against dav1d 1.5.5 | 55 of 55 committed streams, 456 frames | in `zig build test`; `tools/cross_check.py` makes these and more |
| 28 damaged streams that libaom v3.15.3 refuses at the last unit and at no earlier one | refused at the same unit, 28 of 28 | `testdata/refused`, `tools/check_refused.py`; in `zig build test` |
| headers against ffmpeg's `trace_headers` | 120 files, 799 frame headers, 32,775 fields | `tools/check_headers.py` |
| packets against ffprobe: IVF, WebM (known and unknown sizes), Matroska, MP4 (progressive, faststart, fragmented), OBU | 117 of 117 remuxed files, 1,071 packets | `tools/check_demux.py`; 7 files in `zig build test` |
| RGB against swscale (BT.601 limited range, nearest chroma) | largest difference 1 of 255, at 8 and 10 bits | by hand, one frame each |

The 242 vectors by group: `b8-00-quantizer` 64, `b10-00-quantizer` 64, `b8-01-size` 100,
`02-allintra`, `03-sizeup`, `03-sizedown`, `04-cdfupdate`, `05-mv`, `06-mfmv`,
`16-intra_only-intrabc-extreme-dv`, `22-svc-L1T2`, `22-svc-L2T1-2`, `22-svc-L2T2-2`, and
`23-film_grain-50` and `24-monochrome` at both depths.

Outside the Main profile, Argon's profile 1 sets (4:4:4) give 855 of 855: core 731, core_special 55,
not_annexb 14, not_annexb_special 55. Of the profile 2 sets 156 of 1,012 decode; the others that were
looked at are 12-bit, which is refused, as are five of the seven `profile_switching` streams. Argon's
stress, error and large scale tile sets were not run: the mirror leaves them out.

Where a stream breaks a rule of the specification, decoders may differ. Of 153,999 units of damaged
streams, dav1d 1.5.5 and this decoder gave the same picture for 117,472 and both refused 27,504. This
one alone refused 8,907, dav1d alone 22, and 94 gave different pictures (`AUDIT.md`). One rule is not
checked: the padding bits that end a tile's data.

In one place this decoder follows libaom and dav1d and not the text of the specification:
super-resolution narrows no frame below 16 samples.

Sources:

- vectors: `https://storage.googleapis.com/aom-test-data/<name>`, checked against libaom's own
  SHA-1 list; SHA-256 of the committed ones in `testdata/libaom/SHA256SUMS`
- Argon: `https://streams.videolan.org/argon/argon.tar.zst`, 2,604,963,881 bytes, SHA-512
  `36fa7be8dd16d226...bbce3a77` as published beside it
- specification: `https://github.com/AOMediaCodec/av1-spec` commit
  `5e04f3f75e73a5898d7616c47c52f032144b8f80`; `tools/gen_tables.py` generates the tables from it

Fuzzing: `zig build test` decodes 600 damaged streams and walks 20,000 damaged containers. The `fuzz`
program (ReleaseSafe, seeds 71 to 78, four minutes each) ran 251,209 further cases on 25 Dec 2026:
189,584 temporal units decoded, 591,966 refused, no crash. Mutation tests are in `MUTATIONS.md`.

Speed, against dav1d 1.5.5 on one thread of a rented AMD EPYC 7B12 virtual machine, 25 Dec 2026: 40
pictures of 1280x720 made by SVT-AV1 (preset 6, CRF 32), ReleaseFast, best of three.

| clip | this decoder | dav1d | dav1d without its assembly |
|---|---|---|---|
| zoom and rotation, 8 bits | 0.71 s | 0.21 s | 0.64 s |
| moving pattern with noise, 8 bits | 0.52 s | 0.11 s | 0.23 s |
| zoom and rotation, 10 bits | 0.73 s | 0.24 s | 0.77 s |

ReleaseSafe takes 1.3 to 1.4 times as long. A stream with 4x2 tiles decoded at 55 pictures per second on
one thread and 125 on four.

## What is not supported

- High and Professional profiles: 4:4:4, 4:2:2 and 12-bit streams. 12-bit is refused with
  `error.Unsupported`. 4:4:4 and 4:2:2 at 8 and 10 bits are parsed and decoded by the same
  general code but are not part of the promise; see the results for what was run.
- Large scale tile decoding (tile list OBUs): `error.Unsupported`.
- Metadata OBUs (HDR light levels, timecodes, ITU-T T.35) are skipped, not reported.
- The decoder model (buffer timing, Annex E) is parsed and not enforced.
- MP4: edit lists are not applied and encrypted samples are not decrypted. A movie fragment with
  several track fragments has to say where each one's data starts (a base offset, or
  `default-base-is-moof`); otherwise it is `error.Unsupported`. Matroska: laced blocks
  are refused. Containers are read from one contiguous buffer, not streamed.
- H.264, HEVC, VP9: out of scope.
- RGB output replicates chroma samples, and ignores transfer functions: HDR (PQ, HLG) pictures
  come out in their own transfer curve, not tone-mapped.

## Hostile input

Every length, count and position is checked against the data; container tables are walked in
place and allocate nothing. An MP4 can describe far more packets than its length suggests, because
sample tables may point at the same bytes again and again: callers bound the number they take. Block
recursion is at most six levels deep. Requirements of the specification that later stages rely on
(motion vector range, intra block copy source, reference size ratio, segment ids, Golomb length,
frame ids, tile order, the trailing bits of headers) are errors when broken, and a tile that runs out
of data stops at the next superblock. Planes are cleared when allocated, so a stream cannot show old
memory.

Memory has two bounds. A frame larger than `max_frame_samples` (default 35,651,584, the largest
picture of AV1 level 6.3) is refused before anything is allocated for it, and a shown frame that would
bring the pictures waiting for `next` above `max_queued_samples` is refused with `error.QueueFull`.
A 1280x720 stream decoded in 30 to 41 bytes per luma sample at its peak, all reference frames
included. A few bytes of input are enough to reach the bounds, and at the defaults they allow
gigabytes: a program that takes streams from strangers should set both to what it needs.

An error drops the frame being decoded and empties the reference slots it was to fill, so a later
frame either decodes to the right picture or is refused. The decoder stays usable. A few bytes can
also ask for a whole picture's worth of work; `max_frame_samples` bounds that too.

## Layout

| file | what |
|---|---|
| `src/container/` | demuxers |
| `src/av1/bits.zig`, `obu.zig`, `header.zig` | bit reader, OBU framing, sequence and frame headers |
| `src/av1/symbol.zig`, `cdf.zig`, `tile.zig` | arithmetic decoder, probabilities, block syntax and coefficients |
| `src/av1/mvpred.zig`, `inter.zig`, `intra.zig`, `transform.zig` | motion vector prediction, prediction, inverse transforms |
| `src/av1/deblock.zig`, `cdef.zig`, `restore.zig`, `grain.zig` | loop filters, super-resolution, film grain |
| `src/av1/tables.zig`, `cdf_defaults.zig` | generated by `tools/gen_tables.py` from the specification's source |
| `src/av1/decoder.zig` | reference frames, frame order, output |

Transforms, motion compensation filters, blending and CDEF are written once over a vector width: width
1 is the scalar decoder, and tests compare the two bit for bit. Warped motion uses eight lanes. The
other loops are scalar source.

## Licences

`testdata/libaom` holds test vectors published by the Alliance for Open Media; their licence is
`testdata/libaom/LICENSE`. `testdata/refused` and `testdata/state` were made by changing bits of the
streams in `testdata/libaom` and `testdata/cross`; SHA-256 in `testdata/refused/SHA256SUMS`. Tables come
from the AV1 specification.
