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
zig build test                    # see docs/TESTING.md
zig build test-state              # only the decoder's behaviour over damaged and unusual streams
zig build fuzz                    # zig-out/bin/fuzz SECONDS SEED testdata/libaom testdata/cross
```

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

## Licences

`testdata/libaom` holds test vectors published by the Alliance for Open Media; their licence is
`testdata/libaom/LICENSE`. `testdata/refused` and `testdata/state` were made by changing bits of the
streams in `testdata/libaom` and `testdata/cross`; SHA-256 in `testdata/refused/SHA256SUMS`. Tables come
from the AV1 specification.

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [Source files](docs/LAYOUT.md)
- [What the audit covered](AUDIT.md)
