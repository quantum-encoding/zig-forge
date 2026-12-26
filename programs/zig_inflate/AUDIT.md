# Audit of zig_inflate

26 December 2026, by a session that did not write the code, from commit `ed7f6cc7`. Zig 0.17.0 with
the forge's patches and Zig 0.16.0, x86_64 Linux.

## Read

`src/lib.zig`, `src/inflate16.zig`, the tests, and the decoder it wraps, `std/compress/flate/Decompress.zig`
of 0.17.0, against RFC 1950, 1951 and 1952. `src/testing.zig` as far as the tests use it.

## Found and mended

Headers were not judged. std's decoder reads past the parts of a header that say whether it is whole,
and the wrapper did not look at them either. These were taken, and zlib refuses all of them:

- a zlib header whose check bits are wrong;
- a zlib header that asks for a preset dictionary, whose data then decodes to something else;
- gzip with reserved flags, which may announce a field that would be read as data;
- gzip with a wrong header CRC-16.

`Inflate` reads the header itself and gives std the stream from its first block on, with either
version of Zig. The expected answers in the tests are zlib's.

## Run

| What | Result |
|---|---|
| `zig build test`, 0.17.0 and 0.16.0, empty caches | 19 of 19 with both |
| `tools/fuzz.zig` against zlib 1.2.13, ReleaseSafe, 0.17.0 | two runs of ten minutes on 16 cores, 11,415,950 streams, no difference; the slowest took 131 ms |
| The same built with 0.16.0, so with `inflate16.zig` | two runs of five minutes, 5,410,118 streams, no difference; the slowest took 134 ms |
| The same on the code before the change | a difference within the first streams |
| `zig-lens --strict` | clean |
| Mutations, `tests/mutations/inflate.json`, 8 of them new | 23 of 23 red |

The fuzzer writes deflate bit by bit (complete, incomplete and oversubscribed codes, symbols that do not
exist, distances up to and past the start), or takes what zlib makes at any level, puts it in any
container, with one to three gzip members, and damages a third of it. Input comes in pieces through
buffers of 10 to 300 bytes. Both decoders must agree on whether the stream is whole, on each byte, and
on where it ends. For a refused stream only the refusal and the bytes before it are compared, not
whether it counts as cut short or as damaged.

## Known, and left

- Time is bounded by the length of the input, not by `max`: see README.
- After a gzip stream with `.leave`, one more byte of the input is awaited, to see whether another
  member follows. With a live connection that can wait for ever; zlib streams do not have this.

## Not looked at

The encoder (`std.compress.flate.Compress`), which the tests only use; 32-bit and big-endian targets;
`readHttpBody` against anything but the loopback server of the tests.
