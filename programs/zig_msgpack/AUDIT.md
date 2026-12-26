# Audit of zig_msgpack

26 December 2026, by a session that did not write the code, from commit `14ea9efb`. Zig 0.17.0 with
the forge's patches, x86_64 Linux, and the same as a 32-bit program. The audit before the promotion is in
`README.md`.

## Read

`src/decoder.zig`, `src/encoder.zig`, `src/lib.zig`, `src/fuzz.zig` and `build.zig`, asking what somebody
can do who writes the message. The demo and the benchmark were not looked at. No program of this
repository uses the library.

## Found and mended

| | What | Test |
|---|---|---|
| shown | On a 32-bit target, `skip()` counted a map of 2^31 entries or more wrong: with 2^31 it was over after the header, in `ReleaseFast`, and what follows was read as the next value; `ReleaseSafe` panicked | skip counts the values of the largest maps, which `zig build test` also runs as a 32-bit program |
| read | Who passes over an array or a map that is an entry's value gets its elements as the next entries of the outer map. `README.md` did not say so, and its example did it | `drain()` is new, for values and iterators: a drained value does not give its elements to the map around it |

The README called the library "streaming"; it works in buffers.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 184 of 184 |
| `tools/partner.py`, two seeds with the 64-bit and two with the 32-bit program, 900 s each, `ReleaseSafe`, against msgpack-python 1.2.4 | 17.4 million messages: 10,097,443 read by both, all the same; 6,862,207 refused by both; no crash |
| The same messages written anew | 8,143,290 without floats, each as msgpack-python writes it |
| 38 changes of the code, one at a time | 35 compiled, 34 noticed |
| `zig-lens --strict` | clean |

`read()`, `skip()` and `drain()` ended at the same byte each time. msgpack-python alone refused 485,905
messages, all with extension types that are reserved (-2 to -128), which this library gives to the caller.

The change that no test notices is the check of a length before the bytes are taken, which is made again when
they are.

## What to know

- `len()` of an array or a map is what the sender claims, up to 2^32 - 1. Don't allocate by it.
- `read()` and `skip()` take one value; what is behind it is for the caller to refuse (`hasMore()`).
- Keys can be there twice, and of any type.
- After `BufferOverflow` the encoder has written a part of the value.
