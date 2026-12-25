//! What SMTP and IMAP have in common below the commands: a connection the caller gives, and
//! lines read from it.

const std = @import("std");

pub const Error = error{
    /// The caller's transport failed or ran into its timeout.
    TransportFailed,
    /// The peer closed the connection.
    Closed,
};

/// A connected stream. The calls may block; timeouts are the transport's own.
pub const Transport = struct {
    ctx: *anyopaque,
    /// Zero at the end of the stream.
    recvFn: *const fn (ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize,
    sendFn: *const fn (ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void,
    /// Whether it is encrypted and the peer authenticated. Passwords are only sent if it is.
    secure: bool = false,
    /// The tls-exporter channel binding of RFC 9266, for SCRAM-SHA-256-PLUS.
    binding: ?[32]u8 = null,

    pub fn recv(t: *const Transport, buf: []u8) error{TransportFailed}!usize {
        return t.recvFn(t.ctx, buf);
    }

    pub fn sendAll(t: *const Transport, bytes: []const u8) error{TransportFailed}!void {
        return t.sendFn(t.ctx, bytes);
    }
};

/// Bytes received and not used yet.
pub const Input = struct {
    transport: Transport,
    buf: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub const LineError = Error || error{
        /// Longer than `max_line`, or it ends with a CR or LF alone.
        BadLine,
    };

    pub const max_line = 8190;

    /// Without its CRLF. Good until the next call. A CR or LF alone is an error: two programs
    /// that split lines differently can be told different things.
    pub fn line(in: *Input) LineError![]const u8 {
        var seen: usize = 0;
        while (true) {
            const have = in.buf[in.start..in.end];
            if (std.mem.indexOfAnyPos(u8, have, seen, "\r\n")) |i| {
                if (have[i] == '\n') return error.BadLine;
                if (i + 1 < have.len) {
                    if (have[i + 1] != '\n') return error.BadLine;
                    in.start += i + 2;
                    return have[0..i];
                }
                seen = i;
            } else seen = have.len;
            if (have.len == in.buf.len) return error.BadLine;
            try in.fill();
        }
    }

    /// Appends a line of any length up to `max`, its CRLF included, to `out`. As strict as `line`.
    pub fn lineInto(in: *Input, a: std.mem.Allocator, out: *std.ArrayList(u8), max: usize) (Error || std.mem.Allocator.Error || error{ BadLine, TooLarge })!void {
        const start = out.items.len;
        while (true) {
            if (in.start == in.end) try in.fill();
            const have = in.buf[in.start..in.end];
            const cr = out.items.len > start and out.items[out.items.len - 1] == '\r';
            const n = if (cr) 1 else (std.mem.indexOfAny(u8, have, "\r\n") orelse have.len - 1) + 1;
            if (cr != (have[n - 1] == '\n')) return error.BadLine;
            if (out.items.len - start + n > max) return error.TooLarge;
            try out.appendSlice(a, have[0..n]);
            in.start += n;
            if (cr) return;
        }
    }

    /// At least one byte more, and room is made for it. Only when the buffer is not full.
    fn fill(in: *Input) Error!void {
        if (in.start != 0) {
            std.mem.copyForwards(u8, in.buf[0 .. in.end - in.start], in.buf[in.start..in.end]);
            in.end -= in.start;
            in.start = 0;
        }
        const n = try in.transport.recv(in.buf[in.end..]);
        if (n == 0) return error.Closed;
        in.end += n;
    }

    /// The next bytes, as many as there are, at most `max`. For literals.
    pub fn some(in: *Input, max: usize) Error![]const u8 {
        std.debug.assert(max != 0);
        if (in.start == in.end) try in.fill();
        const n = @min(max, in.end - in.start);
        defer in.start += n;
        return in.buf[in.start..][0..n];
    }

    pub fn isEmpty(in: *const Input) bool {
        return in.start == in.end;
    }
};

/// A transport over a script, for tests: gives what the peer says in pieces, keeps what is sent.
pub const Script = struct {
    peer: []const u8,
    piece: usize = 1 << 20,
    /// Never gives more than one line at once, as from a peer that waits for its turn.
    by_line: bool = false,
    sent_to: ?*std.Io.Writer = null,
    sends: usize = 0,

    pub fn transport(s: *Script) Transport {
        return .{ .ctx = s, .recvFn = recv, .sendFn = send };
    }

    fn recv(ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize {
        const s: *Script = @ptrCast(@alignCast(ctx));
        const end = if (s.by_line) if (std.mem.indexOfScalar(u8, s.peer, '\n')) |i| i + 1 else s.peer.len else s.peer.len;
        const n = @min(buf.len, end, s.piece);
        @memcpy(buf[0..n], s.peer[0..n]);
        s.peer = s.peer[n..];
        return n;
    }

    fn send(ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void {
        const s: *Script = @ptrCast(@alignCast(ctx));
        s.sends += 1;
        if (s.sent_to) |w| w.writeAll(bytes) catch return error.TransportFailed;
    }
};

test "lines" {
    const t = std.testing;
    for ([_]usize{ 1, 2, 3, 100 }) |piece| {
        var s: Script = .{ .peer = "one\r\n\r\nthree\r\nrest", .piece = piece };
        var in: Input = .{ .transport = s.transport() };
        try t.expectEqualStrings("one", try in.line());
        try t.expectEqualStrings("", try in.line());
        try t.expectEqualStrings("three", try in.line());
        try t.expectError(error.Closed, in.line());
        for ([_][]const u8{ "a\nb\r\n", "a\rb\r\n", "a\r\r\n", "\n", &@as([8192]u8, @splat('x')) }) |bad| {
            s = .{ .peer = bad, .piece = piece };
            in = .{ .transport = s.transport() };
            try t.expectError(error.BadLine, in.line());
        }
        for ([_][]const u8{ "\r\n", "a\r\n", "ab\r\nc", "a\nb\r\n", "a\rb\r\n", "a\r\r\n", "\n", "abcd\r\n", "a" }, [_]?anyerror{ null, null, null, error.BadLine, error.BadLine, error.BadLine, error.BadLine, error.TooLarge, error.Closed }) |peer, want| {
            s = .{ .peer = peer, .piece = piece };
            in = .{ .transport = s.transport() };
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(t.allocator);
            if (want) |e| try t.expectError(e, in.lineInto(t.allocator, &out, 5)) else {
                try in.lineInto(t.allocator, &out, 5);
                try t.expect(std.mem.endsWith(u8, out.items, "\r\n") and std.mem.startsWith(u8, peer, out.items));
            }
        }
        const long = @as([Input.max_line]u8, @splat('x')) ++ "\r\n";
        s = .{ .peer = long, .piece = piece };
        in = .{ .transport = s.transport() };
        try t.expectEqual(Input.max_line, (try in.line()).len);
    }
}
