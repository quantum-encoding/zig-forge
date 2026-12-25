//! The ASCII armor: strict PEM (RFC 7468, figure 3), with white space allowed around it.

const std = @import("std");
const base64 = std.base64.standard;

const columns = 64;
const line_bytes = columns / 4 * 3;
pub const begin = "-----BEGIN AGE ENCRYPTED FILE-----";
pub const end = "-----END AGE ENCRYPTED FILE-----";
/// Before the armor, and after it.
pub const max_whitespace = 1024;

pub const Decoder = struct {
    reader: *std.Io.Reader,
    state: enum { before, inside, last, finished, failed } = .before,
    line: [line_bytes]u8 = undefined,
    at: usize = 0,
    len: usize = 0,

    pub const Error = error{ ReadFailed, MalformedArmor };

    /// Decodes a line if there is none, and tells how much of it is left. None: the end.
    fn fill(d: *Decoder) Error!usize {
        if (d.at < d.len) return d.len - d.at;
        errdefer d.state = .failed;
        while (true) switch (d.state) {
            .before => {
                try d.skipWhitespace();
                var buf: [columns + 1]u8 = undefined;
                if (!std.mem.eql(u8, try d.textLine(&buf), begin)) return error.MalformedArmor;
                d.state = .inside;
            },
            .inside, .last => {
                var buf: [columns + 1]u8 = undefined;
                const text = try d.textLine(&buf);
                if (std.mem.eql(u8, text, end)) {
                    try d.nothingFollows();
                    d.state = .finished;
                    return 0;
                }
                if (d.state == .last or text.len == 0) return error.MalformedArmor;
                const n = base64.Decoder.calcSizeForSlice(text) catch return error.MalformedArmor;
                base64.Decoder.decode(d.line[0..n], text) catch return error.MalformedArmor;
                if (n < line_bytes) d.state = .last;
                d.at = 0;
                d.len = n;
                return n;
            },
            .finished => return 0,
            .failed => return error.MalformedArmor,
        };
    }

    fn next(d: *Decoder) Error!?u8 {
        return d.reader.takeByte() catch |e| switch (e) {
            error.EndOfStream => null,
            error.ReadFailed => error.ReadFailed,
        };
    }

    /// Up to the first line that has something in it, but not into that line.
    fn skipWhitespace(d: *Decoder) Error!void {
        var line_start = true;
        for (0..max_whitespace + 1) |_| {
            const c = d.reader.peekByte() catch |e| return switch (e) {
                error.EndOfStream => error.MalformedArmor,
                error.ReadFailed => error.ReadFailed,
            };
            if (!std.ascii.isWhitespace(c)) return if (line_start) {} else error.MalformedArmor;
            line_start = c == '\n';
            d.reader.toss(1);
        }
        return error.MalformedArmor;
    }

    /// Without its end: a line feed, with or without a carriage return, or the end of the file.
    fn textLine(d: *Decoder, buf: *[columns + 1]u8) Error![]const u8 {
        var n: usize = 0;
        while (try d.next()) |c| {
            if (c == '\n') break;
            if (n == buf.len) return error.MalformedArmor;
            buf[n] = c;
            n += 1;
        }
        if (n > 0 and buf[n - 1] == '\r') n -= 1;
        return if (n > columns) error.MalformedArmor else buf[0..n];
    }

    fn nothingFollows(d: *Decoder) Error!void {
        for (0..max_whitespace + 1) |_| {
            const c = try d.next() orelse return;
            if (!std.ascii.isWhitespace(c)) return error.MalformedArmor;
        }
        return error.MalformedArmor;
    }
};

/// Where an age file is read from.
pub const Source = union(enum) {
    binary: *std.Io.Reader,
    armored: Decoder,

    pub const Error = Decoder.Error;
    pub const Format = enum { detect, binary, armored };

    /// The reader needs a buffer, of any size.
    pub fn init(reader: *std.Io.Reader, format: Format) error{ReadFailed}!Source {
        const armored = switch (format) {
            .binary => false,
            .armored => true,
            // The header of a binary file starts with a letter.
            .detect => if (reader.peekByte()) |c| c == begin[0] or std.ascii.isWhitespace(c) else |e| switch (e) {
                error.EndOfStream => false,
                error.ReadFailed => return error.ReadFailed,
            },
        };
        return if (armored) .{ .armored = .{ .reader = reader } } else .{ .binary = reader };
    }

    pub fn byte(s: *Source) Error!?u8 {
        switch (s.*) {
            .binary => |r| return r.takeByte() catch |e| switch (e) {
                error.EndOfStream => null,
                error.ReadFailed => error.ReadFailed,
            },
            .armored => |*d| {
                if (try d.fill() == 0) return null;
                defer d.at += 1;
                return d.line[d.at];
            },
        }
    }

    /// Less than asked for only at the end.
    pub fn read(s: *Source, out: []u8) Error!usize {
        switch (s.*) {
            .binary => |r| return r.readSliceShort(out),
            .armored => |*d| {
                var n: usize = 0;
                while (n < out.len) {
                    const some = @min(try d.fill(), out.len - n);
                    if (some == 0) break;
                    @memcpy(out[n..][0..some], d.line[d.at..][0..some]);
                    d.at += some;
                    n += some;
                }
                return n;
            },
        }
    }
};

/// Where an age file is written to.
pub const Sink = struct {
    writer: *std.Io.Writer,
    armored: bool,
    started: bool = false,
    line: [line_bytes]u8 = undefined,
    len: usize = 0,

    pub fn write(s: *Sink, bytes: []const u8) std.Io.Writer.Error!void {
        if (!s.armored) return s.writer.writeAll(bytes);
        try s.start();
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, line_bytes - s.len);
            @memcpy(s.line[s.len..][0..n], rest[0..n]);
            s.len += n;
            rest = rest[n..];
            if (s.len == line_bytes) try s.flushLine();
        }
    }

    pub fn finish(s: *Sink) std.Io.Writer.Error!void {
        if (!s.armored) return;
        try s.start();
        if (s.len > 0) try s.flushLine();
        try s.writer.writeAll(end ++ "\n");
    }

    fn start(s: *Sink) std.Io.Writer.Error!void {
        if (!s.started) try s.writer.writeAll(begin ++ "\n");
        s.started = true;
    }

    fn flushLine(s: *Sink) std.Io.Writer.Error!void {
        var text: [columns + 1]u8 = undefined;
        const n = base64.Encoder.encode(text[0..columns], s.line[0..s.len]).len;
        text[n] = '\n';
        try s.writer.writeAll(text[0 .. n + 1]);
        s.len = 0;
    }
};
