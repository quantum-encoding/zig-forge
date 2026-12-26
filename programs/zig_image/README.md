# zig_image

`zig_image` decodes PNG and APNG, JPEG, GIF, WebP and AVIF from untrusted bytes to 8-bit RGBA,
upright and in sRGB, and encodes PNG, baseline JPEG and lossless WebP. Pure Zig, no C; it uses
`zig_inflate` and, for AVIF, `zig_video` from this repository.

It does no I/O and has no threads: memory comes from the caller's allocator, encoded files go to
the caller's `std.Io.Writer`. It compiles for freestanding x86_64 and aarch64.

```zig
var image = try zig_image.decode(gpa, bytes, .{});     // of an animation, its still picture or first frame
defer image.deinit(gpa);
// image.width, image.height, image.pixels: R, G, B, A, alpha not multiplied in, no gaps
image.toPremultipliedArgb(surface, stride);

const animation = try zig_image.Animation.open(gpa, bytes, .{});
defer animation.close();
while (try animation.next()) |frame| show(frame.pixels, frame.delay_ms); // whole canvases

try zig_image.encode.png(gpa, writer, image, .{});
try zig_image.encode.jpeg(gpa, writer, image, .{ .quality = 85 });
try zig_image.encode.webp(gpa, writer, image, .{});
```

`info` reads the headers only. `Options`:

- `limits`: sides, pixels, frames, pixels over all frames, bytes of memory, bytes of a colour
  profile. Sizes are checked before memory is taken for them. Past a limit is `error.TooLarge`.
  They bound the time as well, also for frames of AVIF that are decoded and never shown; `AUDIT.md`
  has the slowest files.
- `damage`: `.refuse` (the default: `error.Damaged`) or `.keep`, which gives what could be read
  with `image.complete` false. APNG and animated WebP frames are always refused when damaged.
- `orient`: turn by EXIF (JPEG, PNG, WebP) or crop and turn by the container (AVIF).
- `to_srgb`: convert from the file's profile. `image.color` says whether that was needed and
  whether the profile could be used.

| Format | Read | Not read |
|---|---|---|
| PNG | every colour type, depth and interlacing, tRNS, gAMA/cHRM/sRGB/iCCP, eXIf | 16 bits are reduced to 8 |
| APNG | all disposals and blends | |
| JPEG | baseline, extended, progressive; grey, YCbCr, RGB, CMYK, YCCK; restarts; 8 bits | arithmetic coding, lossless, 12 bits, DNL |
| GIF | 87a and 89a, all disposals; the background is transparent, as in browsers | |
| WebP | lossy, lossless, alpha, animation | |
| AVIF | 8 and 10 bits, 4:2:0, 4:2:2, 4:4:4, monochrome, grids, alpha, sequences, clap/irot/imir | 12 bits, gain maps (ignored), sample transforms, overlays, tone mapping of PQ and HLG |
| ICC | versions 2 and 4: grey, matrix, and A2B0 tables for RGB and CMYK; perceptual | named colours, device links, Lab or other device spaces, multi-process elements, black point compensation |

The encoders write 8 bits a channel and no metadata. PNG picks the smallest of grey, palette, RGB
and RGBA. JPEG writes over a background colour where the picture is not opaque. WebP is lossless
only, without the format's colour transform and with one set of codes for the whole picture: on the 128
pictures below its files are 15 % larger than cwebp's. There is no encoder for animations, lossy
WebP, GIF or AVIF.

## Checked against

`zig build test` compares 502 committed files with what other decoders make of them
(`testdata/README.md`), and `tools/compare.py` and `tools/compare_encoders.py` do it for larger
sets, to the bit unless noted. Run on 25 Dec 2026:

| | Reference | Same |
|---|---|---|
| PNG | libpng 1.6 | 505 of 522, and 17 refused by both |
| APNG | Pillow (within 2), else ffmpeg | 41 of 54, 12 refused by both |
| JPEG | djpeg, libjpeg-turbo a09e1684 | 661 of 666 |
| GIF | Pillow, else gif2webp and anim_dump | 183 of 188, 2 refused by both |
| WebP | dwebp and anim_dump, libwebp 7dbad401 | 324 of 324 |
| AVIF | avifdec, libavif 5fe987bb without libyuv | 178 of 216, 4 refused by both |
| ICC | Little CMS 2 | within 1 of 255 on 41 profiles |
| JPEG encoder | cjpeg, five settings | same bytes for 128 of 128 pictures |
| PNG, WebP encoders | read back by Pillow and dwebp | 128 of 128 |

The rest:

- APNG: one 16-bit file where Pillow gives a different alpha.
- JPEG: three kinds listed above as not read, and two damaged files that djpeg shows in part.
- GIF: one that Pillow finds too large; one whose later frame is larger than the screen, which only
  the first frame may make larger here; one with garbage after its only frame, which Pillow counts.
- AVIF: 28 files of 12 bits, one sample transform, one stream with an error that dav1d passes over,
  and four that avifdec refuses for reasons that do not change the picture (transforms not marked
  essential, gain map versions, a tile used twice).

libpng's simplified interface gives wrong values for interlaced 16-bit PNGs, so those four of
PngSuite are compared with their twins that are not interlaced.

`zig build test` also cuts and damages every file, fails every allocation in turn, and checks that
sizes past the limits are refused before memory is taken. `MUTATIONS.md` lists 50 broken rules,
each seen by a test.

```sh
zig build test
zig build fuzz && zig-out/bin/fuzz 60 1 testdata/*/      # seconds, seed, folders
zig build && zig-out/bin/zimg                            # info, raw, time, png, webp, jpeg
zig build partners && zig-out/bin/partners 60 1 testdata/*/  # against libpng, libjpeg-turbo, libwebp, giflib
```

Which programs of this repository could use it, and how: `MIGRATION.md`.
