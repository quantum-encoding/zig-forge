# zig_zstd

Encodes and decodes Zstandard (RFC 8878), and decodes .xz, in Zig without C or other
packages: a library, and the command line tools `zzstd`, `zunzstd` and `zzstdcat`.

The core has no input or output of its own. It takes the caller's allocator, reads and
writes the caller's buffers a piece at a time, and compiles for freestanding targets.

## Library

```zig
const zstd = @import("zig_zstd");

const packed = try zstd.compressAlloc(gpa, plain, .{ .level = 9 });
const back = try zstd.decompressAlloc(gpa, packed, max_size, .{});

// In pieces. `finish` tells whether the input ended where a frame does.
var d: zstd.Decoder = try .init(gpa, .{ .window_max = zstd.http_window_max });
defer d.deinit();
const step = try d.decode(in, out); // step.in taken, step.out written
try d.finish();

var e: zstd.Encoder = try .init(gpa, .{ .level = 3, .long = true });
defer e.deinit();
const s = try e.encode(in, out, .end); // .run, .flush or .end, until s.done

var x: zstd.Xz = try .init(gpa, .{ .memory_max = 64 << 20 }); // decode and finish as above
```

- `Encoder`: levels -131072 to 22, a window of 1 KiB to 2 GiB, long distance matching,
  checksums, the content's size, dictionaries (trained ones, or any content), flushing.
- `Decoder`: every frame of RFC 8878, skippable frames, dictionaries, checksums. A frame
  that needs a window over `window_max` (128 MiB unless told otherwise) is refused before
  memory is taken. RFC 9659 allows 8 MiB in HTTP: `http_window_max`. Who knows how much a frame
  may hold gives `content_max`, and its window takes no more memory than that.
- `Xz`: streams one after the other with padding, LZMA2, Delta, and the filters for x86,
  PowerPC, IA-64, ARM, ARM Thumb, SPARC, ARM64 and RISC-V. CRC32, CRC64 and SHA-256 are
  verified, and so are all sizes, paddings and the index. `memory_max` limits everything
  that is allocated.

Data is given out before the checksum at the end of its frame or block can be verified.
Whoever cannot take it back has to wait for the end.

The decoder is stricter than zstd: it refuses what the RFC calls corrupt where zstd 1.5.7
lets it through (bits left over in a Huffman stream, an offset beyond the window, content of
another size than the header has). Over 6,000 damaged frames it accepted nothing that zstd
refused.

## Tools

`zzstd` has the options, messages and exit statuses of zstd 1.5.7, and its `-d` reads .xz
too. By its name the same program is `zunzstd` (`-d`) or `zzstdcat` (`-dcf`).
`tools/compare_cli.py` runs 212 commands with both: 200 behave the same, and the 12 that
do not are listed with their reasons in `tools/compare_cli.expected`.

`zig_core_utils` still ships its own `zzstd`, which only decodes. Until it switches to this
one, do not install both.

A file gets its name only when it is complete, so that a failure leaves neither half a file
nor damage to an older one.

`--rm` is more careful than zstd's. The new file gets the extended attributes and access
control list of the original. The original goes when the new file and its name were flushed
to the disk, and only if it is still the file that was read, unchanged. Otherwise it stays,
with a message and status 1. Capabilities, SELinux labels and set-ID bits are never copied.

## Not supported

- Making dictionaries (`--train`), benchmarks (`-b`), `--adapt`, `--rsyncable`,
  `--target-compressed-block-size`, `--[no-]compress-literals`, and of `--zstd=` all but
  the window log. The tool says so and does nothing.
- More than one thread. `-T` and `-B` are accepted and change nothing.
- Frames of zstd before 0.8, and frames without a magic number.
- Writing .xz; reading .lzma, .lz, .gz and .lz4.

## Size and speed

All twelve files of the Silesia corpus (211,938,580 bytes), one thread, on an otherwise idle
Google Cloud e2-standard-8, against zstd 1.5.7:

| Level | zstd, bytes | here, bytes | difference | zstd, MB/s | here, MB/s |
|---:|---:|---:|---:|---:|---:|
| 1 | 73,229,468 | 73,708,234 | +0.65% | 402 | 251 |
| 2 | 69,332,724 | 69,874,642 | +0.78% | 314 | 205 |
| 3 | 66,137,723 | 66,602,776 | +0.70% | 208 | 152 |
| 4 | 64,958,218 | 65,422,250 | +0.71% | 195 | 142 |
| 5 | 62,751,501 | 62,896,647 | +0.23% | 106 | 75 |
| 6 | 61,239,847 | 61,377,605 | +0.22% | 78 | 59 |
| 7 | 60,258,866 | 60,356,117 | +0.16% | 68 | 45 |
| 9 | 59,081,628 | 59,206,569 | +0.21% | 51 | 31 |
| 12 | 57,919,879 | 58,101,610 | +0.31% | 24 | 16 |
| 15 | 56,881,103 | 57,253,688 | +0.66% | 5.8 | 4 |
| 19 | 52,891,946 | 53,105,968 | +0.40% | 2.1 | 1 |

Decoding what zstd writes at level 3, against `zstd -b3`, and files of `xz -6`, against xz 5.8.2:

| File | zstd, MB/s | here, MB/s | xz, MB/s | here, MB/s |
|---|---:|---:|---:|---:|
| dickens | 841 | 684 | 110 | 87 |
| mozilla | 959 | 700 | 97 | 68 |
| sao | 694 | 600 | 47 | 35 |
| xml | 1837 | 1322 | | |

## Tests

`zig build test` runs the unit and anchor tests, and compiles the core for three
freestanding targets. What the vectors are and where they are from: `vectors/README.md`.
What was broken to see the tests fail: `MUTATIONS.md`.

The tests named "guarded" run the vectors and damaged files with every buffer, the caller's
and the library's, directly before a page that faults when touched and again directly after
one (Linux and macOS). The encoder runs so on small inputs at 16 levels.

These need the reference programs, and were run with zstd 1.5.7 and xz 5.8.2:

- `tools/interop.sh`: zstd decodes what is encoded here, at 14 levels, in pieces and with long
  matches, and the other way round.
- `tools/interop-xz.sh`: files that xz writes with every filter, and 2,400 damaged ones.
- `tools/damaged.py`: 6,000 damaged .zst files, judged by both.
- `tools/compare_cli.py`: the command line.
- `zig_core_utils/audit/parity.py` and `tool-faults.py` with this `zzstd`: 78 of 84 cases like
  zstd, 3 with another message, 3 where it leaves no partial output or stops earlier at damage;
  and `--rm` with each system call made to fail or be the last, 342 checks, nothing lost.

`zig build fuzz -Doptimize=ReleaseSafe` builds a fuzzer for the decoders, dictionaries and
the encoder: `fuzz SECONDS SEED FILE...`. It uses the same guards, so it finds reads and
writes outside a buffer in `-Doptimize=ReleaseFast` too. `zig build partners` builds one that
decodes damaged files with libzstd and liblzma as well, and compares; `AUDIT.md` has what came of it.
