# Reading messages safely with zig_msgpack

## Zero-copy lifetime contract

`Value.string`, `Value.binary`, and `Value.ext.data` are **zero-copy slices borrowed from the input buffer** you passed to `Decoder.init`. This is intentional — the library does no allocation on the hot path — and it means:

> The caller MUST keep the input buffer alive for as long as any `Value`, `ArrayIterator`, `MapIterator`, or `Extension` derived from it is still in use.

Don't do this:

```zig
fn parseMessage(input_owned: []u8) !void {
    var dec = msgpack.Decoder.init(input_owned);
    const v = try dec.read();
    allocator.free(input_owned);   // 💥 v.string now dangles
    useString(v.string);            // use-after-free
}
```

Do this instead — defer the free until after all `Value`s are consumed:

```zig
fn parseMessage(input_owned: []u8) !void {
    defer allocator.free(input_owned);
    var dec = msgpack.Decoder.init(input_owned);
    const v = try dec.read();
    useString(v.string);            // ✓ input still alive
}
```

If you need to outlive the input buffer, **copy the slice** before the input is freed:

```zig
const v = try dec.read();
const owned = try allocator.dupe(u8, v.string);
defer allocator.free(owned);
```

The same rule applies to `ArrayIterator` and `MapIterator` — they hold a `*Decoder` which holds the input slice.

## Walking trees safely (external recursive walkers)

`Decoder.skip()` enforces its own depth cap, but if you walk the parsed tree recursively in your own code (e.g. to convert it to a domain type), the depth cap doesn't extend into your stack frames. You must bound your own recursion explicitly. The recommended pattern matches msgpack-c and serde:

```zig
fn walkValue(value: msgpack.Value, depth: u32, max_depth: u32) !void {
    if (depth >= max_depth) return error.MaxDepthExceeded;
    switch (value) {
        .array => |arr| {
            var iter = arr;
            while (try iter.next()) |inner| try walkValue(inner, depth + 1, max_depth);
        },
        .map => |m| {
            var iter = m;
            while (try iter.next()) |entry| {
                try walkValue(entry.key, depth + 1, max_depth);
                try walkValue(entry.value, depth + 1, max_depth);
            }
        },
        else => {}, // primitive — nothing to recurse into
    }
}

// Call as: try walkValue(root_value, 0, dec.max_depth);
```

The library design decision (and why the depth counter lives on `skip()` rather than on the iterators themselves) is documented at the top of `src/decoder.zig`. Short version: Zig has no destructors on non-allocated structs, so a lazy iterator can't reliably tell when its container is "done," which makes iterator-driven depth bookkeeping either over-count or under-count. The explicit walker pattern above is what every production msgpack library does.

## Drain what you do not read

An `ArrayIterator` or `MapIterator` reads on from where the decoder is. If the value that `next()` returned is an array or a map and you don't read it to its end, the elements that are left are taken for elements of the container around it: of `{"note": ["role", "admin"]}`, a reader that passes over `note` gets the key `role` next, and so a sender can place keys that a check of the outer map does not see. Call `value.drain()` for each container that you pass over, or `iter.drain()` for one that you stop reading in the middle.

`drain()` skips each remaining element with `skip()` and has its depth limit.

## Single-use Decoder convention

A `Decoder` is intended to parse one message. Reuse across messages is unsupported — build a fresh `Decoder` per message. The same applies to iterators: don't try to share or interleave iterators that hold the same underlying decoder pointer (their `next()` calls each advance the shared position; interleaving will read at corrupt offsets).

## What the decoder and encoder refuse

This is a wire-format library at a hostile boundary. The decoder is hardened against the standard family of MessagePack DoS / parsing attacks:

| Defense | Mechanism |
|---|---|
| **Recursion DoS via deep nesting** | `Decoder.max_depth` (default 512) caps the depth of `skip()` via an iterative work-stack. External recursive walkers must bound themselves to the same `max_depth` (see "Walking trees safely" below). |
| **Integer overflow on length prefixes** | All `pos + len` computations go through `std.math.add(usize, ...)`. On 32-bit targets (Android ARMv7, WASM) a hostile u32 length plus `pos` cannot wrap to bypass the bounds check. |
| **Length-vs-buffer sanity** | After reading any `str` / `bin` / `ext` length header, the decoder eagerly errors with `UnexpectedEndOfData` if the claimed length exceeds the remaining input. Failure surfaces at the header, not after a partial read. |
| **Iterator poisoning on partial failure** | If an `ArrayIterator.next()` or `MapIterator.next()` errors mid-element, the iterator's `remaining` is forced to 0. Subsequent `next()` calls return `null` cleanly instead of reading at a corrupted byte offset. |
| **MapIterator atomicity** | The `remaining` counter only decrements after BOTH key and value reads succeed. A key-read or value-read failure does not advance the iterator past the partial entry. |
| **UTF-8 validation (opt-in)** | `Decoder.readStringValidated()` checks the bytes via `std.unicode.utf8ValidateSlice` and errors with `InvalidUtf8` on malformed input. Use this for strings that flow into UTF-8-aware downstream code. `readString` returns raw bytes (faster, opaque). |
| **Containers that are passed over** | `Value.drain()` skips what an array or map holds. Without it the outer iterator would take the inner elements for its own (see "Drain what you do not read" below). |
| **Reserved opcode rejection** | The never-used `0xc1` byte errors with `InvalidFormat`. |

The encoder is hardened against silent data corruption:

| Defense | Mechanism |
|---|---|
| **Deterministic float encoding** | Callers must pick `writeFloat32` (5 bytes) or `writeFloat64` (9 bytes) explicitly. This matters for any protocol that hashes or signs the encoded form. |
| **Timestamp nanosecond validation** | `writeTimestamp` rejects `nanoseconds >= 1_000_000_000` with `error.InvalidNanoseconds`. Without this, a u32 value ≥ 2³⁰ would silently overflow the 30-bit nanoseconds field of the packed timestamp-64 representation. `Decoder.readTimestamp()` / `decodeTimestamp(ext)` mirror the same check on the decode side (hostile ts64/ts96 payloads claiming out-of-range nanoseconds are rejected with `error.InvalidTimestamp`). |
| **Overflow-safe writes** | Same `std.math.add` guard as the decoder, on the writer side. |

## Limitations

- **`skip()` uses a fixed-size work-stack, not Zig call frames.** It is iterative — its explicit stack is sized `DEFAULT_MAX_DEPTH` (512 `usize` slots), so it cannot overflow the machine stack no matter how deeply nested the input is. Nesting past `max_depth` (or past 512, whichever is smaller) returns `error.MaxDepthExceeded`. Raising `max_depth` above 512 does **not** raise the effective `skip()` limit — the backing buffer is fixed — but it is memory-safe (never an out-of-bounds write). Lower `max_depth` if you want a tighter cap.
- **No streaming I/O.** The decoder operates on a complete in-memory slice. For very large payloads, splice them in chunks at the application level.
- **Single-use Decoder.** See note above.
