//! Checked decoding of gzip and zlib data, and of HTTP response bodies.
//!
//! `std.compress.flate.Decompress` reads the gzip CRC-32 and length and the
//! zlib Adler-32 into `container_metadata` and leaves comparing them to its
//! caller; a caller that does not gets damaged data with no error. It passes
//! over the header's own check bits, reserved flags and CRC-16.
//! `std.http.Client` ends a body whose connection closed before its
//! Content-Length was reached as an ordinary end of stream. The readers here
//! turn both into errors.

const std = @import("std");
const flate = std.compress.flate;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const Container = flate.Container;

/// The decoder without the checks, with the interface of
/// `std.compress.flate.Decompress`, for a caller that accepts a wrong checksum
/// or has none. In Zig 0.16 std's own takes more than there is from a stream
/// that is cut short, which crashes or reads outside the input.
pub const Decoder = if (@import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 0 }) == .lt)
    @import("inflate16.zig")
else
    flate.Decompress;
pub const max_window_len = flate.max_window_len;

/// Streams the decoded bytes through `reader`. The end of the stream is only
/// reported once the checksum has been compared: until `reader` returns
/// `EndOfStream`, what it delivered is unverified. After `ReadFailed`, `err`
/// says why.
///
/// A gzip stream may hold several members (RFC 1952 §2.2); their contents are
/// joined, each checked against its own trailer. Raw deflate has no checksum,
/// so only its structure is checked.
pub const Inflate = struct {
    reader: Reader,
    err: ?Error = null,
    decoder: Decoder,
    container: Container,
    trailing: Trailing,
    crc: std.hash.Crc32 = .init(),
    adler: std.hash.Adler32 = .{},
    len: u32 = 0,
    begun: bool = false,
    done: bool = false,

    /// The decoder's window and the bytes `reader` holds for its caller.
    pub const buffer_len = flate.max_window_len + 4096;

    /// `Truncated`: the input ended early. `ReadFailed`: the input reader
    /// failed. The rest mean the data is damaged or is not what it says.
    pub const Error = error{ Truncated, InvalidStream, ChecksumMismatch, LengthMismatch, TrailingData, ReadFailed };

    /// What input after the end of the stream means.
    pub const Trailing = enum {
        /// `error.TrailingData`.
        reject,
        /// Left unread in the input, for a format that continues after it.
        leave,
    };

    /// `input` needs a buffer of at least 10 bytes. `buffer` is at least
    /// `buffer_len` long and must outlive the reader.
    pub fn init(input: *Reader, container: Container, trailing: Trailing, buffer: []u8) Inflate {
        std.debug.assert(buffer.len >= buffer_len);
        return .{
            .reader = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer[flate.max_window_len..],
                .seek = 0,
                .end = 0,
            },
            .decoder = .init(input, container, buffer[0..flate.max_window_len]),
            .container = container,
            .trailing = trailing,
        };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Inflate = @alignCast(@fieldParentPtr("reader", r));
        if (self.err != null) return error.ReadFailed;
        while (!self.done) {
            if (!self.begun) {
                self.begin() catch |why| return self.fail(why);
                self.begun = true;
            }
            const decoded = self.decoder.reader.peekGreedy(1) catch |e| switch (e) {
                error.EndOfStream => {
                    self.endMember() catch |why| return self.fail(why);
                    continue;
                },
                error.ReadFailed => return self.fail(switch (self.decoder.err orelse error.ReadFailed) {
                    error.EndOfStream => error.Truncated,
                    error.ReadFailed => error.ReadFailed,
                    else => error.InvalidStream,
                }),
            };
            const n = try w.write(limit.sliceConst(decoded));
            switch (self.container) {
                .gzip => self.crc.update(decoded[0..n]),
                .zlib => self.adler.update(decoded[0..n]),
                .raw => {},
            }
            self.len +%= @truncate(n);
            self.decoder.reader.toss(n);
            return n;
        }
        return error.EndOfStream;
    }

    fn fail(self: *Inflate, why: Error) error{ReadFailed} {
        self.err = why;
        return error.ReadFailed;
    }

    /// Reads the container's header. std's decoder passes over the parts of it that say
    /// whether it is whole, so it is given the stream from the first block on.
    fn begin(self: *Inflate) Error!void {
        var head: Header = .{ .input = self.decoder.input };
        switch (self.container) {
            .gzip => try head.gzip(),
            .zlib => {
                const cmf = try head.byte();
                const flags = try head.byte();
                if (cmf & 15 != 8 or cmf >> 4 > 7) return error.InvalidStream;
                if ((@as(u16, cmf) << 8 | flags) % 31 != 0) return error.InvalidStream;
                // FDICT: the data needs a dictionary, and there is no way to give one.
                if (flags & 0x20 != 0) return error.InvalidStream;
            },
            .raw => {},
        }
        self.decoder.state = .block_header;
    }

    const Header = struct {
        input: *Reader,
        crc: std.hash.Crc32 = .init(),

        fn byte(h: *Header) Error!u8 {
            const b = h.input.takeByte() catch |e| switch (e) {
                error.EndOfStream => return error.Truncated,
                error.ReadFailed => |x| return x,
            };
            h.crc.update(&.{b});
            return b;
        }

        fn gzip(h: *Header) Error!void {
            for ("\x1f\x8b\x08") |want| if (try h.byte() != want) return error.InvalidStream;
            const flags = try h.byte();
            // RFC 1952 §2.3.1.2: these may announce a field, and what follows would be misread.
            if (flags & 0xe0 != 0) return error.InvalidStream;
            for (0..6) |_| _ = try h.byte();
            if (flags & 4 != 0) {
                const low: u16 = try h.byte();
                const len = @as(u16, try h.byte()) << 8 | low;
                for (0..len) |_| _ = try h.byte();
            }
            // The name and the comment, each up to a zero.
            for ([2]u8{ 8, 16 }) |flag| if (flags & flag != 0) while (try h.byte() != 0) {};
            if (flags & 2 != 0) {
                const want: u16 = @truncate(h.crc.final());
                const low: u16 = try h.byte();
                if (@as(u16, try h.byte()) << 8 | low != want) return error.ChecksumMismatch;
            }
        }
    };

    fn endMember(self: *Inflate) Error!void {
        switch (self.decoder.container_metadata) {
            .gzip => |stored| {
                if (stored.crc != self.crc.final()) return error.ChecksumMismatch;
                if (stored.count != self.len) return error.LengthMismatch;
            },
            .zlib => |stored| if (stored.adler != self.adler.adler) return error.ChecksumMismatch,
            .raw => {},
        }
        const input = self.decoder.input;
        if (self.trailing == .leave and self.container != .gzip) {
            self.done = true;
            return;
        }
        const next = input.peekByte() catch |e| switch (e) {
            error.EndOfStream => {
                self.done = true;
                return;
            },
            error.ReadFailed => |x| return x,
        };
        // The first magic byte is enough to call it a member: a damaged
        // header is then an error, not the end of the data.
        if (self.container == .gzip and next == 0x1f) {
            self.decoder = .init(input, .gzip, self.decoder.reader.buffer);
            self.crc = .init();
            self.len = 0;
            self.begun = false;
            return;
        }
        if (self.trailing == .reject) return error.TrailingData;
        self.done = true;
    }
};

pub const DecodeError = Inflate.Error || error{ OutOfMemory, StreamTooLong };

/// Decode the whole of `data`. More than `max` decoded bytes is
/// `error.StreamTooLong`. Memory grows with the output, never from a size the
/// data claims.
pub fn decodeAlloc(gpa: std.mem.Allocator, data: []const u8, container: Container, max: usize) DecodeError![]u8 {
    var input: Reader = .fixed(data);
    return decodeReaderAlloc(gpa, &input, container, .reject, max);
}

/// `decodeAlloc` from a reader.
pub fn decodeReaderAlloc(gpa: std.mem.Allocator, input: *Reader, container: Container, trailing: Inflate.Trailing, max: usize) DecodeError![]u8 {
    const buffer = try gpa.alloc(u8, Inflate.buffer_len);
    defer gpa.free(buffer);
    var inflate: Inflate = .init(input, container, trailing, buffer);
    return readAllAlloc(gpa, &inflate.reader, max) catch |e| switch (e) {
        error.ReadFailed => return inflate.err.?,
        else => |x| return x,
    };
}

/// Read to the end of the stream; exactly `max` bytes is allowed.
/// `appendRemaining` refuses at its limit without looking for the end.
fn readAllAlloc(gpa: std.mem.Allocator, r: *Reader, max: usize) error{ ReadFailed, OutOfMemory, StreamTooLong }![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try r.appendRemaining(gpa, &list, .limited(max +| 1));
    return list.toOwnedSlice(gpa);
}

pub const BodyError = DecodeError || error{ IncompleteBody, UnsupportedEncoding };

/// Read the body of a `std.http.Client` response, undoing the gzip or deflate
/// coding std asks servers for by default. `error.IncompleteBody` when the
/// connection closed before the body's end.
pub fn readHttpBody(gpa: std.mem.Allocator, response: *std.http.Client.Response, max: usize) BodyError![]u8 {
    // RFC 9112 §6.3: these have no body, whatever their headers say.
    switch (response.head.status) {
        .no_content, .not_modified => return gpa.alloc(u8, 0),
        else => {},
    }
    const coding = response.head.content_encoding;
    const request = response.request;
    var transfer_buffer: [8192]u8 = undefined;
    const raw = response.reader(&transfer_buffer);
    const body = switch (coding) {
        .identity => try readAllAlloc(gpa, raw, max),
        .gzip => try decodeReaderAlloc(gpa, raw, .gzip, .reject, max),
        .deflate => try decodeReaderAlloc(gpa, raw, .zlib, .reject, max),
        else => return error.UnsupportedEncoding,
    };
    errdefer gpa.free(body);
    if (!httpBodyComplete(&request.reader)) return error.IncompleteBody;
    return body;
}

/// Whether a body std reported as ended had reached its Content-Length. The
/// chunked reader reports its own truncation.
pub fn httpBodyComplete(reader: *const std.http.Reader) bool {
    return reader.state != .body_remaining_content_length;
}

/// A loopback server and damaged responses, for tests.
pub const testing = @import("testing.zig");

test {
    _ = @import("tests.zig");
    _ = testing;
}
