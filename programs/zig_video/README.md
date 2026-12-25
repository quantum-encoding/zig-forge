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

`Options` holds the limits and choices: the largest frame (`max_frame_samples`), the operating
point, all spatial layers or only the highest, film grain on or off, and the executor.
`color.toRgb8` converts a picture to 8-bit RGB; `writers` writes PNG and Y4M.

```sh
zig build                         # zig-out/bin/zvideo
zvideo png FILE PREFIX            # PREFIX0001.png, ...
zvideo y4m FILE OUT               # "-" for standard output
zvideo md5|yuv|time|headers|packets FILE
zig build test                    # everything below that is marked "in zig build test"
zig build fuzz                    # zig-out/bin/fuzz SECONDS SEED testdata/libaom testdata/cross
```

## What was run

Decoding is compared by MD5 with decoders and vectors this project did not write. All of it
passes; counts are exact.

| anchor | result | where |
|---|---|---|
| libaom v3.15.3 test vectors `av1-1-b8-*`, `av1-1-b10-*` (every vector in its list), per-frame `.md5` | 242 of 242 vectors, 611 of 611 frames | `tools/fetch_vectors.sh`, `tools/conformance.py`; 125 vectors (334 frames) in `zig build test` |
| Argon conformance suite, profile 0, `md5_ref` of each stream's whole output, all layers | 889 of 889: core 764, core_special 55, not_annexb 15, not_annexb_special 55 | `tools/argon.py` |
| streams from libaom, SVT-AV1 and rav1e with options the vectors lack, against dav1d 1.5.5 | 64 of 64 streams, 627 frames | `tools/cross_check.py`; 53 streams in `zig build test` |
| headers against ffmpeg's `trace_headers` | 660 frame headers, 26,451 fields | `tools/check_headers.py` |
| packets against ffprobe: IVF, WebM (known and unknown sizes), Matroska, MP4 (progressive, faststart, fragmented), OBU | 117 of 117 remuxed files, 1,377 packets | `tools/check_demux.py`; 7 files in `zig build test` |
| RGB against swscale (BT.601 limited range, nearest chroma) | largest difference 1 of 255, at 8 and 10 bits | by hand, one frame each |

The 242 vectors by group: `b8-00-quantizer` 64, `b10-00-quantizer` 64, `b8-01-size` 100,
`02-allintra`, `03-sizeup`, `03-sizedown`, `04-cdfupdate`, `05-mv`, `06-mfmv`,
`16-intra_only-intrabc-extreme-dv`, `22-svc-L1T2`, `22-svc-L2T1-2`, `22-svc-L2T2-2`, and
`23-film_grain-50` and `24-monochrome` at both depths.

Outside the Main profile, Argon's `profile1_not_annexb` (4:4:4) gives 14 of 14, and
`profile_switching` 2 of 7: the other five contain 12-bit sequences, which are refused. The rest
of the profile 1 and 2 sets was not run. Nor were Argon's stress, error and large scale tile sets,
which the mirror leaves out.

Sources:

- vectors: `https://storage.googleapis.com/aom-test-data/<name>`, checked against libaom's own
  SHA-1 list; SHA-256 of the committed ones in `testdata/libaom/SHA256SUMS`
- Argon: `https://streams.videolan.org/argon/argon.tar.zst`, 2,604,963,881 bytes, SHA-512
  `36fa7be8dd16d226...bbce3a77` as published beside it
- specification: `https://github.com/AOMediaCodec/av1-spec` commit
  `5e04f3f75e73a5898d7616c47c52f032144b8f80`; `tools/gen_tables.py` generates the tables from it

Fuzzing: `zig build test` decodes 600 damaged streams and walks 20,000 damaged containers.
The `fuzz` program (ReleaseSafe, 184 seed streams, seed 2) ran 97,382 further cases in ten minutes
on 25 Dec 2026: 79,057 temporal units decoded, 222,726 refused, no crash. Mutation tests are in
`MUTATIONS.md`.

Speed was not a goal of this version. A 1280x720 SVT-AV1 stream with 4x2 tiles decoded at 31
pictures per second on one thread and 61 on four, in ReleaseSafe, on a desktop busy with other
work.

## What is not supported

- High and Professional profiles: 4:4:4, 4:2:2 and 12-bit streams. 12-bit is refused with
  `error.Unsupported`. 4:4:4 and 4:2:2 at 8 and 10 bits are parsed and decoded by the same
  general code but are not part of the promise; see the results for what was run.
- Large scale tile decoding (tile list OBUs): `error.Unsupported`.
- Metadata OBUs (HDR light levels, timecodes, ITU-T T.35) are skipped, not reported.
- The decoder model (buffer timing, Annex E) is parsed and not enforced.
- MP4: edit lists are not applied and encrypted samples are not decrypted. Matroska: laced blocks
  are refused. Containers are read from one contiguous buffer, not streamed.
- H.264, HEVC, VP9: out of scope.
- RGB output replicates chroma samples, and ignores transfer functions: HDR (PQ, HLG) pictures
  come out in their own transfer curve, not tone-mapped.

## Hostile input

Every length, count and position is checked against the data; container tables are walked in
place and allocate nothing. Block recursion is at most six levels deep. Memory is bounded by
`max_frame_samples` (default 35,651,584, the largest picture of AV1 level 6.3): a larger frame
is refused before anything is allocated for it. Requirements of the specification that later
stages rely on (motion vector range, intra block copy source, reference size ratio, segment ids,
Golomb length) are errors when broken. Planes are cleared when allocated, so a stream cannot show old memory.

An error drops the frame being decoded and leaves the decoder usable. As with any video format,
a few bytes can ask for a whole picture's worth of work; callers that care about time should
lower `max_frame_samples`.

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

Transforms, motion compensation filters and CDEF are written once over a vector width: width 1
is the scalar decoder, and tests compare the two bit for bit. The other loops are scalar source.

## Licences

`testdata/libaom` holds test vectors published by the Alliance for Open Media; their licence is
`testdata/libaom/LICENSE`. Tables come from the AV1 specification.
