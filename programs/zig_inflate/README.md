# zig_inflate

Checked gzip, zlib and raw deflate decoding over `std.compress.flate`, and complete-or-error HTTP bodies over `std.http.Client`. No dependencies, no libc.

std reads the checksum at the end of a gzip or zlib stream and leaves comparing it to the caller, and it ends an HTTP body whose connection closed too early as an ordinary end of stream. Here both are errors.

```zig
const zig_inflate = @import("zig_inflate");

// A whole buffer. At most `max` decoded bytes, or error.StreamTooLong.
const data = try zig_inflate.decodeAlloc(gpa, bytes, .gzip, max);

// A std.http.Client response: undoes gzip/deflate, checks the checksum and the length.
const body = try zig_inflate.readHttpBody(gpa, &response, max);

// Streaming. Bytes are unverified until the reader returns EndOfStream.
var buffer: [zig_inflate.Inflate.buffer_len]u8 = undefined;
var inflate: zig_inflate.Inflate = .init(input, .gzip, .reject, &buffer);
_ = inflate.reader.streamRemaining(out) catch |e| return inflate.err orelse e;
```

- **Errors:** `Truncated`, `InvalidStream`, `ChecksumMismatch`, `LengthMismatch`, `TrailingData`, `ReadFailed` (the input's own failure); for HTTP also `IncompleteBody`.
- **gzip** may hold several members; they are joined and each is checked.
- **Raw deflate** has no checksum. A ZIP reader compares the CRC-32 in the directory itself.
- **Data after the stream** is `TrailingData` with `.reject`, and left unread with `.leave`, for a container that goes on (a git pack).
- `zig_inflate.testing` is a loopback server with a good, a bit-flipped and two truncated responses, for the tests of programs that read HTTP.

Import it by path: `b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig") })`.

Tests: `zig build test`. Mutations to replay against them: `tests/mutations/inflate.json`, with `../http_sentinel/tools/mutate.zig`.
