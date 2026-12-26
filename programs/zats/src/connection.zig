//! NATS Client Connection
//!
//! What has arrived of one client and what waits to be sent to it. Knows no other connection.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const posix = std.posix;

pub const ConnectionState = enum {
    /// INFO is sent; CONNECT has not come.
    info_sent,
    ready,
    /// Nothing more is read or delivered; what waits is sent, then it ends.
    closing,
};

pub const DEFAULT_MAX_PENDING: usize = 64 * 1024 * 1024; // as nats-server
const small_buffer = 4096;
/// An empty buffer above this goes back to the allocator.
const kept_buffer = 64 * 1024;

pub const ClientConnection = struct {
    fd: posix.socket_t,
    id: u64,
    limits: protocol.Limits,
    in: std.ArrayListUnmanaged(u8) = .empty,
    in_start: usize = 0,
    /// Length of the command given out last. It stays where it is until the next is asked for.
    in_taken: usize = 0,
    out: std.ArrayListUnmanaged(u8) = .empty,
    out_start: usize = 0,
    /// Where a message begins, at or before `out_start`.
    out_message: usize = 0,
    max_pending_bytes: usize = DEFAULT_MAX_PENDING,
    state: ConnectionState = .info_sent,
    verbose: bool = false,
    pedantic: bool = false,
    /// Whether it gets what it publishes itself.
    echo: bool = true,
    /// Whether it understands HMSG.
    headers: bool = false,
    no_responders: bool = false,
    /// Milliseconds of the server's clock.
    opened_at: i64 = 0,
    heard_at: i64 = 0,
    closing_at: i64 = 0,
    pings_unanswered: u32 = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, fd: posix.socket_t, id: u64) ClientConnection {
        return .{ .fd = fd, .id = id, .limits = .{}, .allocator = allocator };
    }

    pub fn deinit(self: *ClientConnection) void {
        self.in.deinit(self.allocator);
        self.out.deinit(self.allocator);
    }

    // ---- in ----

    pub fn appendRecvData(self: *ClientConnection, data: []const u8) !void {
        self.takeAway();
        if (self.in_start == self.in.items.len) {
            self.in_start = 0;
            if (self.in.capacity > kept_buffer) self.in.clearAndFree(self.allocator) else self.in.clearRetainingCapacity();
        } else if (self.in_start > 0 and self.in.unusedCapacitySlice().len < data.len) {
            const rest = self.in.items[self.in_start..];
            std.mem.copyForwards(u8, self.in.items, rest);
            self.in.shrinkRetainingCapacity(rest.len);
            self.in_start = 0;
        }
        if (self.in.capacity == 0) try self.in.ensureTotalCapacityPrecise(self.allocator, @max(small_buffer, data.len));
        try self.in.appendSlice(self.allocator, data);
    }

    fn takeAway(self: *ClientConnection) void {
        self.in_start += self.in_taken;
        self.in_taken = 0;
    }

    /// The next command, or null when none is whole yet. Its slices are good until the next call
    /// of this or of `appendRecvData`. After an error nothing that follows can be understood.
    pub fn nextCommand(self: *ClientConnection) protocol.ParseError!?protocol.Command {
        self.takeAway();
        const rest = self.in.items[self.in_start..];
        if (rest.len == 0) return null;
        const result = protocol.parseLimited(rest, self.limits) catch |err| switch (err) {
            error.IncompleteLine, error.IncompletePayload => return null,
            else => return err,
        };
        self.in_taken = result.bytes_consumed;
        return result.command;
    }

    // ---- out ----

    pub fn pending(self: *const ClientConnection) usize {
        return self.out.items.len - self.out_start;
    }

    fn room(self: *ClientConnection, n: usize) error{ SlowConsumer, OutOfMemory }!void {
        if (n > self.max_pending_bytes -| self.pending()) return error.SlowConsumer;
        self.compact();
        try self.out.ensureUnusedCapacity(self.allocator, n);
    }

    /// Whole messages only: a part of one could not be followed by an error.
    pub fn queueSend(self: *ClientConnection, data: []const u8) error{ SlowConsumer, OutOfMemory }!void {
        if (self.state == .closing) return;
        try self.room(data.len);
        try self.out.appendSlice(self.allocator, data);
    }

    pub fn queueMsg(self: *ClientConnection, subject: []const u8, sid: []const u8, reply_to: ?[]const u8, payload: []const u8) !void {
        if (self.state == .closing) return;
        try self.room(messageSize(subject, sid, reply_to, payload.len));
        const encoded = protocol.encodeMsg(self.out.unusedCapacitySlice(), subject, sid, reply_to, payload);
        if (encoded.len == 0) return error.EncodeFailed;
        self.out.items.len += encoded.len;
    }

    pub fn queueHmsg(self: *ClientConnection, subject: []const u8, sid: []const u8, reply_to: ?[]const u8, headers: []const u8, payload: []const u8) !void {
        if (self.state == .closing) return;
        try self.room(messageSize(subject, sid, reply_to, headers.len + payload.len));
        const encoded = protocol.encodeHmsg(self.out.unusedCapacitySlice(), subject, sid, reply_to, headers, payload);
        if (encoded.len == 0) return error.EncodeFailed;
        self.out.items.len += encoded.len;
    }

    /// What is on its way ends whole, the error follows, and the rest is dropped.
    pub fn fail(self: *ClientConnection, message: []const u8, now: i64) void {
        if (self.state == .closing) return;
        self.state = .closing;
        self.closing_at = now;
        self.advanceMessage();
        if (self.out_message < self.out_start) {
            // Without knowing where it ends nothing can follow it.
            const whole = protocol.parse(self.out.items[self.out_message..]) catch return self.out.shrinkRetainingCapacity(self.out_start);
            self.out.shrinkRetainingCapacity(self.out_message + whole.bytes_consumed);
        } else self.out.shrinkRetainingCapacity(self.out_start);
        self.compact();
        self.out.print(self.allocator, "-ERR '{s}'\r\n", .{message}) catch {};
        if (self.out.capacity > 2 * @max(self.out.items.len, kept_buffer)) self.out.shrinkAndFree(self.allocator, self.out.items.len);
    }

    /// Everything that waits, except what was dropped, was made by the encoders and parses.
    fn advanceMessage(self: *ClientConnection) void {
        while (self.out_message < self.out_start) {
            const m = protocol.parse(self.out.items[self.out_message..]) catch return;
            if (self.out_message + m.bytes_consumed > self.out_start) return;
            self.out_message += m.bytes_consumed;
        }
    }

    fn compact(self: *ClientConnection) void {
        if (self.out_start == self.out.items.len) {
            self.out_start = 0;
            self.out_message = 0;
            if (self.out.capacity > kept_buffer) self.out.clearAndFree(self.allocator) else self.out.clearRetainingCapacity();
        } else if (self.out_start > kept_buffer and self.out_start > self.pending()) {
            self.advanceMessage();
            const rest = self.out.items[self.out_message..];
            std.mem.copyForwards(u8, self.out.items, rest);
            self.out.shrinkRetainingCapacity(rest.len);
            self.out_start -= self.out_message;
            self.out_message = 0;
        }
    }

    /// The first `n` bytes of what waits are on their way.
    pub fn sent(self: *ClientConnection, n: usize) void {
        self.out_start += n;
        self.compact();
    }

    /// Sends what the socket takes.
    pub fn flush(self: *ClientConnection) error{ConnectionClosed}!void {
        while (self.pending() > 0) {
            const data = self.out.items[self.out_start..];
            const n = std.c.send(self.fd, @ptrCast(data.ptr), data.len, no_signal);
            if (n > 0) {
                self.sent(@intCast(n));
                continue;
            }
            switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return,
                else => return error.ConnectionClosed,
            }
        }
    }
};

/// Someone who has gone must not end the program. Where the flag is missing the socket is told.
pub const no_signal: u32 = if (@hasDecl(std.c.MSG, "NOSIGNAL")) std.c.MSG.NOSIGNAL else 0;

pub fn refuseSignal(fd: posix.socket_t) void {
    if (!@hasDecl(std.c.SO, "NOSIGPIPE")) return;
    const on: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
}

fn messageSize(subject: []const u8, sid: []const u8, reply_to: ?[]const u8, payload: usize) usize {
    // The verb, two lengths of twenty digits, the spaces and the line ends.
    return subject.len + sid.len + (if (reply_to) |r| r.len else 0) + payload + 64;
}

// --- Tests ---

const testing = std.testing;

test "commands that arrive together keep their bytes until the next is asked for" {
    var conn: ClientConnection = .init(testing.allocator, 0, 1);
    defer conn.deinit();
    try conn.appendRecvData("PUB first.subject 5\r\nHELLO\r\nPUB second 3\r\nabc\r\nPUB third.one 6\r\nxyz");
    const want = [_][2][]const u8{ .{ "first.subject", "HELLO" }, .{ "second", "abc" }, .{ "third.one", "xyzxyz" } };
    for (want, 0..) |w, i| {
        if (i == 2) {
            try testing.expectEqual(null, try conn.nextCommand());
            try conn.appendRecvData("xyz\r\nPING\r\n");
        }
        const cmd = (try conn.nextCommand()).?;
        try testing.expectEqualStrings(w[0], cmd.pub_msg.subject);
        try testing.expectEqualStrings(w[1], cmd.pub_msg.payload);
    }
    try testing.expect((try conn.nextCommand()).? == .ping);
    try testing.expectEqual(null, try conn.nextCommand());
}

test "a command in pieces of any size" {
    const text = "SUB a.b 1\r\nPUB a.b r 11\r\nhello\r\nyou!\r\nPING\r\n";
    for (1..text.len) |size| {
        var conn: ClientConnection = .init(testing.allocator, 0, 1);
        defer conn.deinit();
        var seen: usize = 0;
        var at: usize = 0;
        while (at < text.len) : (at += size) {
            try conn.appendRecvData(text[at..@min(at + size, text.len)]);
            while (try conn.nextCommand()) |cmd| : (seen += 1) switch (seen) {
                0 => try testing.expectEqualStrings("a.b", cmd.sub.subject),
                1 => try testing.expectEqualStrings("hello\r\nyou!", cmd.pub_msg.payload),
                2 => try testing.expect(cmd == .ping),
                else => return error.TooMany,
            };
        }
        try testing.expectEqual(3, seen);
    }
}

test "what is wrong is an error, not something to wait for" {
    var conn: ClientConnection = .init(testing.allocator, 0, 1);
    defer conn.deinit();
    conn.limits = .{ .max_control_line = 64, .max_payload = 100 };
    try conn.appendRecvData("BLAH\r\n");
    try testing.expectError(error.InvalidCommand, conn.nextCommand());
    var long: ClientConnection = .init(testing.allocator, 0, 1);
    defer long.deinit();
    long.limits = conn.limits;
    try long.appendRecvData(&@as([66]u8, @splat('P')));
    try testing.expectError(error.ControlLineTooLong, long.nextCommand());
}

test "memory of a big message is given back" {
    var conn: ClientConnection = .init(testing.allocator, 0, 1);
    defer conn.deinit();
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try conn.appendRecvData("PUB a 1048576\r\n");
    try conn.appendRecvData(big);
    try testing.expectEqual(null, try conn.nextCommand());
    try conn.appendRecvData("\r\n");
    try testing.expectEqual(1 << 20, (try conn.nextCommand()).?.pub_msg.payload.len);
    try conn.appendRecvData("PING\r\n");
    try testing.expect(conn.in.capacity <= kept_buffer);
    try conn.queueMsg("a", "1", null, big);
    conn.sent(conn.pending());
    try testing.expect(conn.out.capacity <= kept_buffer);
}

test "sent in parts of any size, all arrives once and in order" {
    var conn: ClientConnection = .init(testing.allocator, 0, 1);
    defer conn.deinit();
    var want: std.ArrayListUnmanaged(u8) = .empty;
    defer want.deinit(testing.allocator);
    var got: std.ArrayListUnmanaged(u8) = .empty;
    defer got.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var payload: [3000]u8 = undefined;
    for (0..3000) |i| {
        r.bytes(&payload);
        const p = payload[0..r.uintAtMost(usize, payload.len)];
        try conn.queueMsg("a.b", "12", null, p);
        try want.print(testing.allocator, "MSG a.b 12 {d}\r\n{s}\r\n", .{ p.len, p });
        if (i % 3 != 0) continue;
        const n = r.uintAtMost(usize, conn.pending());
        try got.appendSlice(testing.allocator, conn.out.items[conn.out_start..][0..n]);
        conn.sent(n);
    }
    try got.appendSlice(testing.allocator, conn.out.items[conn.out_start..]);
    try testing.expect(std.mem.eql(u8, want.items, got.items));
}

test "over its limit, a slow reader gets the message begun and then the error" {
    for (0..60) |already| {
        var conn: ClientConnection = .init(testing.allocator, 0, 1);
        defer conn.deinit();
        conn.max_pending_bytes = 200;
        const one = "MSG a.b 12 5\r\nhello\r\n";
        try conn.queueMsg("a.b", "12", null, "hello");
        try conn.queueMsg("a.b", "12", null, "hello");
        try conn.queueMsg("a.b", "12", null, "hello");
        conn.sent(already);
        try testing.expectError(error.SlowConsumer, conn.queueMsg("a.b", "12", null, &@as([200]u8, @splat('x'))));
        conn.fail("Slow Consumer", 0);
        try conn.queueSend("PONG\r\n");
        const whole = (already + one.len - 1) / one.len * one.len;
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.print(testing.allocator, "{s}-ERR 'Slow Consumer'\r\n", .{one[one.len - (whole - already) ..]});
        try testing.expectEqualStrings(text.items, conn.out.items[conn.out_start..]);
    }
}
