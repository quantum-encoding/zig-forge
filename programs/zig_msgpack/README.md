# zig_msgpack

A MessagePack encoder and decoder for Zig that write to and read from buffers of the caller. The decoder is made for
messages from somebody you don't trust. Both follow the
[MessagePack specification](https://github.com/msgpack/msgpack/blob/master/spec.md) and allocate nothing.

## Use

The module is `msgpack`.

### Write

```zig
const msgpack = @import("msgpack");

var buffer: [1024]u8 = undefined;
var enc = msgpack.Encoder.init(&buffer);

try enc.writeMapHeader(2);
try enc.writeString("name");
try enc.writeString("Alice");
try enc.writeString("age");
try enc.writeUint(30);

const wire_bytes: []const u8 = enc.getWritten();
```

### Read a message from somebody else

```zig
const std = @import("std");
const msgpack = @import("msgpack");

var dec = msgpack.Decoder.init(payload);   // keep `payload` alive!
const value = try dec.read();

switch (value) {
    .map => |m| {
        var iter = m;
        while (try iter.next()) |entry| {
            const key_str = switch (entry.key) {
                .string => |s| s,
                else => return error.UnexpectedKeyType,
            };
            if (!std.unicode.utf8ValidateSlice(key_str)) return error.InvalidUtf8;
            // Use entry.value here. Remember: key_str borrows from `payload`.
            // An array or map that you do not read to its end has to be drained:
            try entry.value.drain();
        }
    },
    else => return error.UnexpectedShape,
}
```

For a top-level string call site, `readStringValidated()` does the same in one step:

```zig
var dec = msgpack.Decoder.init(payload);
const s: []const u8 = try dec.readStringValidated();  // errors on bad UTF-8
```

## Three rules

- **Keep the message in memory** as long as you use anything read from it: strings and binary data point into it.
- **Read arrays and maps to the end, or call `drain()`** on them. Otherwise their elements are taken for elements of
  the container around them.
- **Limit the depth of your own recursion.** `skip()` has a limit (512), your code needs one too.

[docs/SAFETY.md](docs/SAFETY.md) has examples of each, and what the decoder refuses.

## Limits

- The whole message has to be in memory; there is no streaming.
- One `Decoder` reads one message.
- `readString` returns the bytes as they are. `readStringValidated` checks that they are UTF-8.

## Tests

`zig build test`; `zig build fuzz --fuzz` tries random bytes on the decoder, `zig build bench` measures the speed.
See [docs/TESTING.md](docs/TESTING.md) and [AUDIT.md](AUDIT.md).
