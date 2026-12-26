# Audit of zig_image

26 December 2026, by a session that did not write the code, from commit `ed7f6cc7`. Zig 0.17.0 with
the forge's patches, x86_64 Linux.

## Read

All of `src/` but the tables of `vp8_tables.zig` and part of the tests, asking what somebody can do who
writes the file or the profile in it. AV1 itself is decoded by `zig_video`, which has an audit of its own.

## Found and mended

Both in AVIF, both only time:

- **Frames that are never shown.** An item may hold any number of AV1 frames, and one that is not shown
  takes 53 bytes at 1920x1080. 1,000 of them, 53 KB, took 6.3 s, and the time grew with their number.
  Pixels to be decoded are counted before any is: 8 times `max_pixels` for a picture, whose colour and
  alpha tiles need less than that together, and 4 times `max_animation_pixels` for a sequence. An item or
  sample has 32 frames at most.
- **References times tiles times properties.** To find the alpha of a grid's tiles, all references were
  gone through for each tile, and all properties for each reference: 6 KB took 15 s. They are gone through
  once, and found by their item. A file has 8,192 references at most, and an item that lists its properties
  twice is refused, as by libavif.

297 AVIF files (libavif's tests, the format's conformance files, `testdata/avif`) give the same result with
these limits and without. Nothing was found that reads or writes outside of memory, in any format.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 22 of 22 |
| `tools/partners.zig`, ReleaseSafe, against libpng 1.6.39, libjpeg-turbo 2.1.5, libwebp 1.2.4, giflib 5.2.1 | 74,173,940 files in 600 s, no crash; the differences are below |
| `src/fuzz.zig`, all formats and profiles | 1,805,508 files in 600 s, no crash, none slower than 0.54 s |
| Mutations, 6 of them new | 50 of 50 red |
| `zig-lens --strict` | clean |

`tools/partners.zig` takes files apart into their chunks, segments or blocks, leaves some out, repeats,
swaps or borrows some from other files, makes the CRCs right again, and flips bits. Where both take a file
and the pixels differ, that is:

- JPEG: a progressive file that ends early, whose blocks libjpeg smooths, or a block whose values leave
  their range, which libjpeg wraps and is clamped here. Of 13 such files in 12,000, 11 are the same with
  libjpeg's smoothing off, and the other two have such blocks.
- GIF: of two control blocks before a picture the last counts here, and giflib gives the first; and a first
  picture that is larger than the canvas makes it larger, as in browsers.
- PNG of 16 bits: libpng's simple interface rounds otherwise. `testdata` compares these another way.
- WebP: a file with frames of an animation and a picture beside them, of which libwebp shows the picture.
  Its simple interface takes no animations otherwise.

What is refused here and shown there: JPEG without Huffman tables, for which libjpeg-turbo has its own;
WebP whose canvas has another size than its picture; PNG with a chunk before IHDR; GIF codes that were never
defined. Taken here and refused there: a PNG or GIF whose picture is whole, with something missing or wrong
behind it, the checksum of the pixels included.

## The slowest files

With the default limits, ReleaseFast:

| File | Bytes | Time |
|---|---|---|
| JPEG 8000x5000 with 60 more scans | 473,608 | 2.2 s |
| the same, baseline | 66,720,396 | 3.4 s |
| GIF 1400x1400 of 2,000 frames of one pixel, each to be undone | 46,020 | 2.0 s |
| lossy WebP 8000x5000 | 71,294 | 0.5 s |
| PNG 8000x5000, 16 bits RGBA | 311,100 | 0.4 s |

Whoever shows pictures of strangers on a small machine should set `max_pixels` and
`max_animation_pixels` to what is needed there.

## Known, and left

- An animation that has exactly `max_animation_pixels` ends with `error.TooLarge` after its last frame.

## Not looked at

32-bit and big-endian targets; Zig 0.16, with which `zig_video` does not compile; AVIF against libavif with damaged files; ICC profiles against Little CMS
beyond the committed ones; how good the encoders are.
