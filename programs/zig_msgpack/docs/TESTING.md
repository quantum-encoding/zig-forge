# How zig_msgpack is tested

## Test architecture (Tier 1 / 2 / 3)

| File | Tier | Purpose |
|---|---|---|
| `src/tier1_anchors.zig` | 1 | Externally-anchored byte vectors from the [MessagePack spec](https://github.com/msgpack/msgpack/blob/master/spec.md). Each test pins encode + decode to a published wire-format sequence written by people who don't work on this library. Removing or weakening these requires a re-audit, not a refactor. |
| `src/decoder.zig` (tests at bottom) | 2 | Failure-mode tests — depth cap, length sanity, iterator poisoning, malformed input, UTF-8 validation. |
| `src/encoder.zig` (tests at bottom) | 2 | Failure-mode tests — nanosecond bounds, buffer overflow, deterministic float widths. |
| `src/comprehensive_test.zig` | 3 | End-to-end encode → decode roundtrips for every type. Cheap to keep, never sufficient on their own. |
| `src/fuzz.zig` | 2 | Structured fuzz harness (`std.testing.fuzz`) feeding the decoder arbitrary bytes; asserts `skip()` and `read()` never crash, over-read, or corrupt memory (including with `max_depth` raised above the fixed stack size). Runs one deterministic iteration under `zig build test`; drive real fuzzing with `zig build fuzz --fuzz`. |

`zig build test` runs all four test entry points (lib, comprehensive, tier1 anchors, fuzz). On x86_64 Linux
it runs the lib tests as a 32-bit program, too. `tools/partner.py` compares the library with msgpack-python; see
[AUDIT.md](../AUDIT.md).
