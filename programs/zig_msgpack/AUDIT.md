# Audit of zig_msgpack

26 December 2026, by a session that did not write the code, from commit `14ea9efb`. Zig 0.17.0 with
the forge's patches, x86_64 Linux, and the same as a 32-bit program. The audit before the promotion is at
the end.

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

## The audit before the promotion, May 2025

| ID | Class | Issue | Fix |
|----|-------|-------|-----|
| H-1 | Coverage | `comprehensive_test.zig` was orphan code, never executed by `zig build test` (22 tests gave false confidence) | Wired into the build's test step alongside `tier1_anchors.zig` |
| H-2 | Coverage | Every existing test was an internal-consistency roundtrip — same failure mode that hid the SHA-256 bug in `zig_base58` | Created `tier1_anchors.zig` with published MessagePack spec byte vectors as ground truth |
| H-3 | DoS + correctness | `skip()` walked nested containers without a depth limit (~50KB hostile payload crashed the process via stack overflow) AND only drained the top level — nested element bytes were left unread, leaving the decoder at the wrong position. | Rewrote `skip()` as an iterative loop with an explicit work-stack capped at `max_depth = 512`. `MaxDepthExceeded` errors immediately on oversized nesting; nested containers are now fully drained. |
| H-4 | Encoder data integrity | `writeTimestamp` accepted any u32 nanoseconds; values ≥ 2³⁰ overflowed into the seconds field of the packed timestamp-64 | Explicit `nanoseconds >= 1_000_000_000` check |
| M-1 | Overflow | `pos + len` could wrap on 32-bit targets | `std.math.add(usize, ...)` in both reader and writer |
| M-2 | Bounds | `str32` / `bin32` / `ext32` headers claiming more bytes than available didn't fail until partway through the read | `ensureCanRead` guard immediately after every length header |
| M-3 | Non-determinism | `writeFloat` auto-promoted f64→f32 when lossless, producing different bytes for the same logical value (footgun for signed/hashed protocols) | Removed. Callers must pick `writeFloat32` / `writeFloat64` explicitly |
| M-4 | Iterator state | `MapIterator.next()` decremented `remaining` before reading; a mid-entry error left the iterator in a corrupt state | `remaining -= 1` only after BOTH key and value reads succeed. Errors poison the iterator (sets `remaining = 0`) |
| M-5 | Lifetime | Zero-copy slice contract was undocumented — naive callers could trigger UAF | Documented in this README + decoder docstring |
| M-6 | Spec compliance | `readString` returned raw bytes (msgpack spec says str = UTF-8) | Added `readStringValidated` opt-in variant; `readString` still returns raw bytes for speed |
| M-7 | Hygiene | No README — failed CLAUDE.md rule #4 | This file |
