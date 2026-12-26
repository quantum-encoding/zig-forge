//! Sockets with a deadline for all that is done on them, and the bodies that come over them.

const std = @import("std");
const http = @import("http/parser.zig");
const posix = std.posix;
const c = std.c;

const is_linux = @import("builtin").os.tag == .linux;
const tick_ms = 250;

/// Monotonic.
pub fn nowMs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn parseAddr(text: []const u8, port: u16) !c.sockaddr.in {
    var ip: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&ip) |*b| {
        const part = parts.next() orelse return error.InvalidAddress;
        // Some read 010 as eight.
        if (part.len > 1 and part[0] == '0') return error.InvalidAddress;
        const n = http.parseDigits(part, 10) orelse return error.InvalidAddress;
        b.* = std.math.cast(u8, n) orelse return error.InvalidAddress;
    }
    if (parts.next() != null) return error.InvalidAddress;
    return .{ .family = c.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ip), .zero = @splat(0) };
}

pub fn waitFor(fd: posix.socket_t, events: i16, timeout_ms: i32) bool {
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    return (posix.poll(&fds, timeout_ms) catch 0) != 0;
}

/// Bytes that all connections together may still hold.
pub const Budget = struct {
    left: std.atomic.Value(usize),

    fn take(self: *Budget, n: usize) error{Busy}!void {
        var have = self.left.load(.monotonic);
        while (true) {
            if (have < n) return error.Busy;
            have = self.left.cmpxchgWeak(have, have - n, .monotonic, .monotonic) orelse return;
        }
    }

    fn give(self: *Budget, n: usize) void {
        _ = self.left.fetchAdd(n, .monotonic);
    }
};

/// What a connection has read, from a budget.
pub const Buffer = struct {
    allocator: std.mem.Allocator,
    budget: *Budget,
    list: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Buffer) void {
        self.budget.give(self.list.capacity);
        self.list.deinit(self.allocator);
    }

    pub fn append(self: *Buffer, bytes: []const u8, limit: usize) error{ TooLarge, Busy, OutOfMemory }!void {
        if (bytes.len > limit - self.list.items.len) return error.TooLarge;
        const need = self.list.items.len + bytes.len;
        if (need > self.list.capacity) {
            const old = self.list.capacity;
            const new = @max(need, old * 2, 1024);
            // While it grows there are two of them.
            try self.budget.take(new);
            errdefer self.budget.give(new);
            try self.list.ensureTotalCapacityPrecise(self.allocator, new);
            self.budget.give(old);
        }
        self.list.appendSliceAssumeCapacity(bytes); // zig-lens-ignore: ASSUME-CAPACITY grown above to at least `need`
    }
};

pub const Conn = struct {
    fd: posix.socket_t,
    deadline: u64,
    /// While false, everything ends.
    running: *const std.atomic.Value(bool),
    buf: [16 * 1024]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub const Error = error{ Timeout, Stopping, Failed };

    /// The socket is made non-blocking.
    pub fn init(fd: posix.socket_t, deadline: u64, running: *const std.atomic.Value(bool)) Conn {
        const flags = c.fcntl(fd, c.F.GETFL);
        _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        if (!is_linux) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &std.mem.toBytes(@as(c_int, 1)), @sizeOf(c_int));
        return .{ .fd = fd, .deadline = deadline, .running = running };
    }

    pub fn wait(self: *Conn, events: i16) Error!void {
        while (true) {
            if (!self.running.load(.acquire)) return error.Stopping;
            const now = nowMs();
            if (now >= self.deadline) return error.Timeout;
            if (waitFor(self.fd, events, @intCast(@min(self.deadline - now, tick_ms)))) return;
        }
    }

    /// Fills the empty buffer. False at the end.
    fn fill(self: *Conn) Error!bool {
        while (true) {
            const n = c.recv(self.fd, &self.buf, self.buf.len, 0);
            if (n >= 0) {
                self.start = 0;
                self.end = @intCast(n);
                return n != 0;
            }
            switch (posix.errno(n)) {
                .INTR => {},
                .AGAIN => try self.wait(posix.POLL.IN),
                else => return error.Failed,
            }
        }
    }

    fn byte(self: *Conn) (Error || error{Ended})!u8 {
        if (self.start == self.end and !try self.fill()) return error.Ended;
        defer self.start += 1;
        return self.buf[self.start];
    }

    /// Whether nothing more has come than was read.
    pub fn isEmpty(self: *const Conn) bool {
        return self.start == self.end;
    }

    pub fn sendAll(self: *Conn, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = c.send(self.fd, rest.ptr, rest.len, if (is_linux) c.MSG.NOSIGNAL else 0);
            if (n >= 0) {
                rest = rest[@intCast(n)..];
            } else switch (posix.errno(n)) {
                .INTR => {},
                .AGAIN => try self.wait(posix.POLL.OUT),
                else => return error.Failed,
            }
        }
    }

    /// Up to and with the first empty line. `error.Closed`: not one byte came.
    pub fn readHead(self: *Conn, out: *Buffer, limit: usize) !void {
        while (true) {
            const b = self.byte() catch |e| return if (e == error.Ended and out.list.items.len == 0) error.Closed else e;
            try out.append(&.{b}, limit);
            if (b == '\n' and std.mem.endsWith(u8, out.list.items, "\r\n\r\n")) return;
        }
    }

    /// The body without its chunks.
    pub fn readBody(self: *Conn, body: http.Body, out: *Buffer, limit: usize) !void {
        switch (body) {
            .none => {},
            .length => |n| {
                if (n > limit) return error.TooLarge;
                try self.readBytes(n, out, limit);
            },
            .until_close => while (true) {
                if (self.isEmpty() and !try self.fill()) return;
                try out.append(self.buf[self.start..self.end], limit);
                self.start = self.end;
            },
            .chunked => while (true) {
                var line: [1024]u8 = undefined;
                const text = try self.readLine(&line);
                const end = std.mem.indexOfScalar(u8, text, ';') orelse text.len;
                const digits = if (end == text.len) text else std.mem.trimEnd(u8, text[0..end], " \t");
                const size = http.parseDigits(digits, 16) orelse return error.InvalidChunk;
                if (size == 0) break;
                if (size > limit - out.list.items.len) return error.TooLarge;
                try self.readBytes(size, out, limit);
                if (try self.byte() != '\r' or try self.byte() != '\n') return error.InvalidChunk;
            },
        }
        if (body != .chunked) return;
        // Trailers, which nobody asked for, up to an empty line.
        var line: [1024]u8 = undefined;
        for (0..http.max_headers) |_| {
            const text = try self.readLine(&line);
            if (text.len == 0) return;
            _ = http.parseHeader(text) catch return error.InvalidChunk;
        }
        return error.InvalidChunk;
    }

    fn readBytes(self: *Conn, n: usize, out: *Buffer, limit: usize) !void {
        var left = n;
        while (left != 0) {
            if (self.isEmpty() and !try self.fill()) return error.Ended;
            const now = @min(left, self.end - self.start);
            try out.append(self.buf[self.start..][0..now], limit);
            self.start += now;
            left -= now;
        }
    }

    fn readLine(self: *Conn, line: []u8) ![]const u8 {
        var len: usize = 0;
        while (true) {
            const b = try self.byte();
            if (b == '\r') {
                if (try self.byte() != '\n') return error.InvalidChunk;
                if (!http.isText(line[0..len])) return error.InvalidChunk;
                return line[0..len];
            }
            if (len == line.len) return error.InvalidChunk;
            line[len] = b;
            len += 1;
        }
    }

    /// Closing at once would take back the answer from a client that is still sending
    /// (RFC 9112 section 9.6).
    pub fn linger(self: *Conn, ms: u64) void {
        _ = c.shutdown(self.fd, c.SHUT.WR);
        self.deadline = nowMs() + ms;
        for (0..1024) |_| if (!(self.fill() catch return)) return;
    }
};

// ── Tests ──

const testing = std.testing;

/// Reads `wire` as it comes one byte at a time, and then the end.
fn received(body: ?http.Body, wire: []const u8, limit: usize, out: *Buffer) !void {
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SkipZigTest;
    defer _ = c.close(fds[0]);
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: c.fd_t, bytes: []const u8) void {
            for (bytes) |*b| if (c.send(fd, @ptrCast(b), 1, if (is_linux) c.MSG.NOSIGNAL else 0) != 1) break;
            _ = c.shutdown(fd, c.SHUT.WR);
        }
    }.run, .{ fds[1], wire });
    defer _ = c.close(fds[1]);
    defer writer.join();
    const running: std.atomic.Value(bool) = .init(true);
    var conn: Conn = .init(fds[0], nowMs() + 10_000, &running);
    if (body) |b| try conn.readBody(b, out, limit) else try conn.readHead(out, limit);
}

test "bodies" {
    const cases = [_]struct { http.Body, []const u8, anyerror![]const u8 }{
        .{ .none, "GET", "" },
        .{ .{ .length = 5 }, "hello, more", "hello" },
        .{ .{ .length = 5 }, "hell", error.Ended },
        .{ .{ .length = 21 }, "", error.TooLarge },
        .{ .until_close, "to the end", "to the end" },
        .{ .until_close, "0123456789012345678901", error.TooLarge },
        // The data of the first chunk looks like the last chunk.
        .{ .chunked, "A;x=\"y\"\r\n10\r\n\r\nabcd\r\n3 ;z\r\nxyz\r\n0\r\nT: 1\r\n\r\nmore", "10\r\n\r\nabcdxyz" },
        .{ .chunked, "000\r\n\r\n", "" },
        .{ .chunked, "3\r\nxyz\r\n", error.Ended },
        .{ .chunked, "0\r\nGET /x HTTP/1.1\r\nHost: a\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "3\r\nxyz\r\n0\r\n", error.Ended },
        .{ .chunked, "15\r\n", error.TooLarge },
        .{ .chunked, "a\r\n0123456789\r\nb\r\n", error.TooLarge },
        .{ .chunked, "ffffffffffffffff\r\n", error.TooLarge },
        .{ .chunked, "10000000000000000\r\n", error.InvalidChunk },
        .{ .chunked, "1\r\nabc\r\n", error.InvalidChunk },
        .{ .chunked, "1\r\nabc0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "5\rXhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "1\r\na\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "+5\r\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "1_0\r\n0123456789abcdef\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, " 5\r\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "5 \r\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "0x5\r\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, ";x\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "5;a\nb\r\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "5\nhello\r\n0\r\n\r\n", error.InvalidChunk },
        .{ .chunked, "5\rhello\r\n0\r\n\r\n", error.InvalidChunk },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        var budget: Budget = .{ .left = .init(1 << 20) };
        {
            var out: Buffer = .{ .allocator = testing.allocator, .budget = &budget };
            defer out.deinit();
            if (case[2]) |want| {
                try received(case[0], case[1], 20, &out);
                try testing.expectEqualStrings(want, out.list.items);
            } else |e| try testing.expectError(e, received(case[0], case[1], 20, &out));
        }
        try testing.expectEqual(1 << 20, budget.left.load(.monotonic));
    }
}

test "heads" {
    const cases = [_]struct { []const u8, anyerror!usize }{
        .{ "GET / HTTP/1.1\r\n\r\nx", 18 },
        .{ "", error.Closed },
        .{ "GET / HTTP/1.1\r\n", error.Ended },
        .{ "GET / HTTP/1.1\r\nX: 01234567890123456789\r\n\r\n", error.TooLarge },
    };
    var budget: Budget = .{ .left = .init(1 << 20) };
    for (cases) |case| {
        var out: Buffer = .{ .allocator = testing.allocator, .budget = &budget };
        defer out.deinit();
        if (case[1]) |want| {
            try received(null, case[0], 32, &out);
            try testing.expectEqual(want, out.list.items.len);
        } else |e| try testing.expectError(e, received(null, case[0], 32, &out));
    }
}

test "a budget is for all buffers together" {
    var budget: Budget = .{ .left = .init(5000) };
    var a: Buffer = .{ .allocator = testing.allocator, .budget = &budget };
    var b: Buffer = .{ .allocator = testing.allocator, .budget = &budget };
    const bytes: [3000]u8 = @splat(0);
    try a.append(&bytes, 9999);
    try testing.expectError(error.Busy, b.append(&bytes, 9999));
    a.deinit();
    try b.append(&bytes, 9999);
    b.deinit();
    try testing.expectEqual(5000, budget.left.load(.monotonic));
}

test "parseAddr" {
    try testing.expectEqual([4]u8{ 10, 0, 0, 255 }, @as([4]u8, @bitCast((try parseAddr("10.0.0.255", 1)).addr)));
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4.5", "1.2.3.256", "1.2.3.+4", "1.2.3.04", "a.b.c.d" }) |t| try testing.expectError(error.InvalidAddress, parseAddr(t, 1));
}
