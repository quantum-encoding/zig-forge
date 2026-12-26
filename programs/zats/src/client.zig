//! NATS Client Library
//!
//! Provides both callback-based and channel-based subscription models.
//! Handles INFO/CONNECT handshake, PING/PONG keepalive, and
//! request/reply with inbox pattern.

const std = @import("std");
const socket = @import("socket.zig");
const protocol = @import("protocol.zig");
const random = @import("random.zig");
const posix = std.posix;

const headers_mod = @import("headers.zig");
const subject_mod = @import("subject.zig");

/// Bytes in a millisecond that a server has to take at least, once `timeout_ms` is over.
const slowest = 100;

/// An INFO of a cluster names many servers.
const max_control_line = 64 * 1024;

pub const Message = struct {
    subject: []const u8,
    reply_to: ?[]const u8,
    /// As they came, for `Headers`.
    headers: ?[]const u8 = null,
    payload: []const u8,
    sid: u64,
    allocator: std.mem.Allocator,

    fn copy(allocator: std.mem.Allocator, sid: u64, subject: []const u8, reply_to: ?[]const u8, headers: ?[]const u8, payload: []const u8) !Message {
        const own_subject = try allocator.dupe(u8, subject);
        errdefer allocator.free(own_subject);
        const own_reply = if (reply_to) |x| try allocator.dupe(u8, x) else null;
        errdefer if (own_reply) |x| allocator.free(x);
        const own_headers = if (headers) |x| try allocator.dupe(u8, x) else null;
        errdefer if (own_headers) |x| allocator.free(x);
        return .{
            .subject = own_subject,
            .reply_to = own_reply,
            .headers = own_headers,
            .payload = try allocator.dupe(u8, payload),
            .sid = sid,
            .allocator = allocator,
        };
    }

    // All fields are owned copies
    pub fn deinit(self: *Message) void {
        self.allocator.free(self.subject);
        if (self.reply_to) |r| self.allocator.free(r);
        if (self.headers) |h| self.allocator.free(h);
        self.allocator.free(self.payload);
    }
};

/// Has the message for its own: `deinit` frees it.
pub const SubscriptionCallback = *const fn (msg: *Message) void;

pub const SubscriptionHandler = union(enum) {
    callback: SubscriptionCallback,
    channel: *ChannelSubscription,
};

pub const ChannelSubscription = struct {
    messages: std.ArrayListUnmanaged(Message),
    max_pending: usize,
    allocator: std.mem.Allocator,
    sid: u64,
    subject: []const u8, // owned

    pub fn init(allocator: std.mem.Allocator, sid: u64, subject: []const u8, max_pending: usize) !*ChannelSubscription {
        const self = try allocator.create(ChannelSubscription);
        errdefer allocator.destroy(self);
        self.* = .{
            .messages = .empty,
            .max_pending = @max(max_pending, 1),
            .allocator = allocator,
            .sid = sid,
            .subject = try allocator.dupe(u8, subject),
        };
        return self;
    }

    pub fn deinit(self: *ChannelSubscription) void {
        for (self.messages.items) |*msg| {
            msg.deinit();
        }
        self.messages.deinit(self.allocator);
        self.allocator.free(self.subject);
        self.allocator.destroy(self);
    }

    /// Get next message (non-blocking). Returns null if none available.
    pub fn next(self: *ChannelSubscription) ?Message {
        if (self.messages.items.len == 0) return null;
        return self.messages.orderedRemove(0);
    }

    /// Check if messages are available.
    pub fn pending(self: *const ChannelSubscription) usize {
        return self.messages.items.len;
    }

    fn push(self: *ChannelSubscription, msg: Message) void {
        if (self.messages.items.len >= self.max_pending) {
            // Drop oldest message
            var old = self.messages.orderedRemove(0);
            old.deinit();
        }
        self.messages.append(self.allocator, msg) catch {
            var lost = msg;
            lost.deinit();
        };
    }
};

pub const ClientConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 4222,
    name: ?[]const u8 = null,
    verbose: bool = false,
    pedantic: bool = false,
    auth_token: ?[]const u8 = null,
    user: ?[]const u8 = null,
    pass: ?[]const u8 = null,
    /// Of a message that the server sends. A longer one ends the connection.
    max_payload: usize = 8 * 1024 * 1024,
    /// For each step of `connect`, and for a server that takes no more; longer messages have more time.
    timeout_ms: u32 = 5000,
};

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

pub const NatsClient = struct {
    fd: posix.socket_t,
    allocator: std.mem.Allocator,
    in: std.ArrayListUnmanaged(u8),
    /// What of `in` is done.
    in_start: usize,
    next_sid: u64,
    subscriptions: std.AutoHashMapUnmanaged(u64, SubscriptionHandler),
    config: ClientConfig,
    connected: bool,
    server_info: ?[]u8, // owned copy of server INFO json
    /// What the server takes in one message.
    server_max_payload: usize,
    /// The text of the last -ERR.
    last_error: ?[]u8,
    answered: bool,
    clock: *const fn () i64 = monotonicMs,

    pub fn init(allocator: std.mem.Allocator, config: ClientConfig) !NatsClient {
        return .{
            .fd = -1,
            .allocator = allocator,
            .in = .empty,
            .in_start = 0,
            .next_sid = 1,
            .subscriptions = .{},
            .config = config,
            .connected = false,
            .server_info = null,
            .server_max_payload = 1024 * 1024,
            .last_error = null,
            .answered = false,
        };
    }

    pub fn deinit(self: *NatsClient) void {
        // Free channel subscriptions
        var it = self.subscriptions.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .channel => |ch| ch.deinit(),
                .callback => {},
            }
        }
        self.subscriptions.deinit(self.allocator);
        self.in.deinit(self.allocator);
        if (self.server_info) |info| self.allocator.free(info);
        if (self.last_error) |text| self.allocator.free(text);
        self.close();
    }

    /// Connect to the NATS server. When this returns the server has let us in; after
    /// `error.Refused` `last_error` says why it did not.
    pub fn connect(self: *NatsClient) !void {
        if (self.fd >= 0) return error.AlreadyConnected;
        // Parse host IP
        const ip = parseIp(self.config.host) orelse return error.InvalidAddress;
        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreationFailed;
        self.fd = @intCast(fd);
        errdefer self.close();
        self.in.clearRetainingCapacity();
        self.in_start = 0;

        // Nothing here may wait but in `waitUntil`, which has an end.
        try socket.setNonblocking(self.fd);
        socket.refuseSignal(self.fd);

        const addr = std.c.sockaddr.in{
            .family = std.c.AF.INET,
            .port = std.mem.nativeToBig(u16, self.config.port),
            .addr = std.mem.nativeToBig(u32, ip),
        };
        const rc = std.c.connect(self.fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in));
        if (rc < 0) {
            switch (posix.errno(rc)) {
                .INPROGRESS, .INTR => {},
                else => return error.ConnectionFailed,
            }
            if (!self.waitUntil(std.c.POLL.OUT, self.clock() + self.config.timeout_ms)) return error.Timeout;
            var failed: c_int = 0;
            var len: std.c.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(self.fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &failed, &len) != 0 or failed != 0) return error.ConnectionFailed;
        }
        self.connected = true;
        try self.shakeHands();
    }

    fn shakeHands(self: *NatsClient) !void {
        const deadline = self.clock() + self.config.timeout_ms;
        if (self.server_info) |old| self.allocator.free(old);
        self.server_info = null;
        while (self.server_info == null) try self.pollUntil(deadline);
        const Info = struct { max_payload: ?u32 = null, tls_required: bool = false };
        const info = std.json.parseFromSlice(Info, self.allocator, self.server_info.?, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
        defer info.deinit();
        // The secrets would go out in the clear.
        if (info.value.tls_required) return error.TlsNotSupported;
        if (info.value.max_payload) |max| self.server_max_payload = max;

        const json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .verbose = self.config.verbose,
            .pedantic = self.config.pedantic,
            .lang = "zig",
            .version = "1.0.0",
            .headers = true,
            .no_responders = true,
            .name = self.config.name,
            .auth_token = self.config.auth_token,
            .user = self.config.user,
            .pass = self.config.pass,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(json);
        const text = try std.fmt.allocPrint(self.allocator, "CONNECT {s}\r\nPING\r\n", .{json});
        defer self.allocator.free(text);
        try self.sendAll(text);
        self.answered = false;
        while (!self.answered) self.pollUntil(deadline) catch |err|
            return if (err == error.ConnectionClosed and self.last_error != null) error.Refused else err;
    }

    /// Returns when the server has taken all that was sent.
    pub fn flush(self: *NatsClient) !void {
        self.answered = false;
        try self.sendAll("PING\r\n");
        const deadline = self.clock() + self.config.timeout_ms;
        while (!self.answered) try self.pollUntil(deadline);
    }

    fn pollUntil(self: *NatsClient, deadline: i64) !void {
        if (self.clock() >= deadline) return error.Timeout;
        self.wait(1);
        try self.poll();
    }

    /// Returns when there is something to `poll` for, or after `timeout_ms`.
    pub fn wait(self: *NatsClient, timeout_ms: u31) void {
        var fds = [1]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 }};
        _ = std.c.poll(&fds, 1, timeout_ms);
    }

    /// False if `deadline` came first.
    fn waitUntil(self: *NatsClient, events: i16, deadline: i64) bool {
        while (true) {
            const left = deadline - self.clock();
            if (left <= 0) return false;
            var fds = [1]std.c.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
            if (std.c.poll(&fds, 1, @intCast(@min(left, 1000))) > 0) return true;
        }
    }

    /// Publish a message to a subject.
    pub fn publish(self: *NatsClient, subject: []const u8, payload: []const u8) !void {
        return self.publishAny(subject, null, payload);
    }

    /// Publish with a reply-to subject.
    pub fn publishWithReply(self: *NatsClient, subject: []const u8, reply_to: []const u8, payload: []const u8) !void {
        return self.publishAny(subject, reply_to, payload);
    }

    fn publishAny(self: *NatsClient, subject: []const u8, reply_to: ?[]const u8, payload: []const u8) !void {
        if (!subject_mod.validLiteral(subject)) return error.InvalidSubject;
        if (reply_to) |r| if (!subject_mod.validLiteral(r)) return error.InvalidSubject;
        if (payload.len > self.server_max_payload) return error.PayloadTooLarge;
        const buf = try self.allocator.alloc(u8, payload.len + subject.len + (if (reply_to) |r| r.len else 0) + 40);
        defer self.allocator.free(buf);
        const encoded = protocol.encodePub(buf, subject, reply_to, payload);
        if (encoded.len == 0) return error.EncodeFailed;
        try self.sendAll(encoded);
    }

    /// Subscribe with a callback handler. Returns the subscription ID.
    pub fn subscribe(self: *NatsClient, subject: []const u8, callback: SubscriptionCallback) !u64 {
        return self.subscribeAny(subject, null, .{ .callback = callback });
    }

    /// Subscribe with a queue group and callback. Returns the subscription ID.
    pub fn subscribeQueue(self: *NatsClient, subject: []const u8, queue: []const u8, callback: SubscriptionCallback) !u64 {
        return self.subscribeAny(subject, queue, .{ .callback = callback });
    }

    /// Subscribe with a channel (bounded queue). Returns the ChannelSubscription.
    pub fn subscribeChannel(self: *NatsClient, subject: []const u8, max_pending: usize) !*ChannelSubscription {
        const ch = try ChannelSubscription.init(self.allocator, self.next_sid, subject, max_pending);
        errdefer ch.deinit();
        _ = try self.subscribeAny(subject, null, .{ .channel = ch });
        return ch;
    }

    fn subscribeAny(self: *NatsClient, subject: []const u8, queue: ?[]const u8, handler: SubscriptionHandler) !u64 {
        if (!subject_mod.validPattern(subject)) return error.InvalidSubject;
        if (queue) |q| if (!protocol.validField(q)) return error.InvalidQueueGroup;
        try self.subscriptions.ensureUnusedCapacity(self.allocator, 1);
        const sid = self.next_sid;
        var sid_buf: [20]u8 = undefined;
        const buf = try self.allocator.alloc(u8, subject.len + (if (queue) |q| q.len else 0) + 40);
        defer self.allocator.free(buf);
        const encoded = protocol.encodeSub(buf, subject, queue, try std.fmt.bufPrint(&sid_buf, "{d}", .{sid}));
        if (encoded.len == 0) return error.EncodeFailed;
        try self.sendAll(encoded);
        self.next_sid += 1;
        self.subscriptions.putAssumeCapacity(sid, handler);
        return sid;
    }

    /// Unsubscribe from a subscription.
    pub fn unsubscribe(self: *NatsClient, sid: u64) !void {
        if (self.subscriptions.fetchRemove(sid)) |entry| {
            switch (entry.value) {
                .channel => |ch| ch.deinit(),
                .callback => {},
            }
        }
        var buf: [64]u8 = undefined;
        var sid_buf: [20]u8 = undefined;
        const sid_str = try std.fmt.bufPrint(&sid_buf, "{d}", .{sid});
        try self.sendAll(protocol.encodeUnsub(&buf, sid_str, null));
    }

    /// Request/reply pattern. Publishes to subject with auto-generated inbox,
    /// waits for a single response with timeout. `error.NoResponders` when the server says that
    /// nobody listens.
    pub fn request(self: *NatsClient, subject: []const u8, payload: []const u8, timeout_ms: u32) !Message {
        // Generate unique inbox subject
        // Unique among all clients of the server: whoever subscribes to it gets the reply.
        var id: [16]u8 = undefined;
        try random.fill(&id);
        const inbox = "_INBOX.".* ++ std.fmt.bytesToHex(id, .lower);

        // Subscribe to inbox via channel
        const ch = try self.subscribeChannel(&inbox, 1);
        defer {
            self.unsubscribe(ch.sid) catch {};
        }

        // Publish with reply-to
        try self.publishWithReply(subject, &inbox, payload);

        // Wait for response with timeout
        const deadline = self.clock() + timeout_ms;
        while (self.clock() < deadline) {
            self.wait(1);
            try self.poll();
            if (ch.next()) |msg| {
                const headers: headers_mod.Headers = .{ .raw = msg.headers orelse return msg };
                const status = headers.status() orelse return msg;
                if (status.code != 503 or msg.payload.len > 0) return msg;
                var none = msg;
                none.deinit();
                return error.NoResponders;
            }
        }

        return error.Timeout;
    }

    /// Process incoming data — dispatch to callbacks and fill channels. Does not wait. After an
    /// error the connection is over.
    pub fn poll(self: *NatsClient) !void {
        if (!self.connected) return error.NotConnected;
        errdefer self.connected = false;
        var buf: [64 * 1024]u8 = undefined;
        const result = std.c.recv(self.fd, &buf, buf.len, std.c.MSG.DONTWAIT);
        if (result == 0) return error.ConnectionClosed;
        if (result < 0) return switch (posix.errno(result)) {
            .AGAIN, .INTR => {},
            else => error.ConnectionClosed,
        };

        if (self.in_start > self.in.items.len / 2) {
            const rest = self.in.items[self.in_start..];
            std.mem.copyForwards(u8, self.in.items, rest);
            self.in.shrinkRetainingCapacity(rest.len);
            self.in_start = 0;
        }
        try self.in.appendSlice(self.allocator, buf[0..@intCast(result)]);
        try self.processReceived();
    }

    fn processReceived(self: *NatsClient) !void {
        while (self.in_start < self.in.items.len) {
            const result = protocol.parseLimited(self.in.items[self.in_start..], .{
                .max_control_line = max_control_line,
                .max_payload = self.config.max_payload,
            }) catch |err| switch (err) {
                error.IncompleteLine, error.IncompletePayload => return,
                else => return error.ProtocolError,
            };
            self.in_start += result.bytes_consumed;

            switch (result.command) {
                .info => |info| try replace(self.allocator, &self.server_info, info.json),
                .err => |text| try replace(self.allocator, &self.last_error, text),
                .ping => try self.sendAll("PONG\r\n"),
                .pong => self.answered = true,
                .msg => |m| try self.dispatch(m.sid, m.subject, m.reply_to, null, m.payload),
                .hmsg => |m| try self.dispatch(m.sid, m.subject, m.reply_to, m.headers, m.payload),
                .ok => {},
                else => return error.ProtocolError,
            }
        }
    }

    fn replace(allocator: std.mem.Allocator, to: *?[]u8, text: []const u8) !void {
        const new = try allocator.dupe(u8, text);
        if (to.*) |old| allocator.free(old);
        to.* = new;
    }

    fn dispatch(self: *NatsClient, sid_text: []const u8, subject: []const u8, reply_to: ?[]const u8, headers: ?[]const u8, payload: []const u8) !void {
        const sid = std.fmt.parseInt(u64, sid_text, 10) catch return;
        const handler = self.subscriptions.get(sid) orelse return;
        var msg = try Message.copy(self.allocator, sid, subject, reply_to, headers, payload);
        switch (handler) {
            .callback => |cb| cb(&msg),
            .channel => |ch| ch.push(msg),
        }
    }

    /// All of it, or the connection is over: a command that breaks off would be finished by the next.
    fn sendAll(self: *NatsClient, data: []const u8) !void {
        errdefer self.connected = false;
        var deadline: ?i64 = null;
        var total: usize = 0;
        while (total < data.len) {
            const result = std.c.send(self.fd, data[total..].ptr, data.len - total, socket.no_signal);
            if (result > 0) {
                total += @intCast(result);
                continue;
            }
            if (result == 0) return error.SendFailed;
            switch (posix.errno(result)) {
                .INTR => {},
                .AGAIN => {
                    // For all of it, or a server that takes a byte now and then could hold us for ever.
                    if (deadline == null) deadline = self.clock() + self.config.timeout_ms + @as(i64, @intCast(data.len / slowest));
                    if (!self.waitUntil(std.c.POLL.OUT, deadline.?)) return error.SendFailed;
                },
                else => return error.SendFailed,
            }
        }
    }

    /// Close the connection.
    pub fn close(self: *NatsClient) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        self.connected = false;
    }
};

fn parseIp(ip_str: []const u8) ?u32 {
    var ip: u32 = 0;
    var parts = std.mem.splitScalar(u8, ip_str, '.');
    for (0..4) |_| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| if (!std.ascii.isDigit(c)) return null;
        ip = ip << 8 | (std.fmt.parseInt(u8, part, 10) catch return null);
    }
    return if (parts.next() == null) ip else null;
}

// --- Tests ---

test "parse IP address" {
    const ip = parseIp("127.0.0.1").?;
    try std.testing.expectEqual(@as(u32, 0x7f000001), ip);

    const ip2 = parseIp("192.168.1.1").?;
    try std.testing.expectEqual(@as(u32, 0xc0a80101), ip2);

    try std.testing.expect(parseIp("invalid") == null);
    try std.testing.expect(parseIp("256.0.0.1") == null);
    try std.testing.expect(parseIp("1.2.3") == null);
    try std.testing.expect(parseIp("1..2.3") == null);
    try std.testing.expect(parseIp("99999999999.0.0.1") == null);
}

test "client init and deinit" {
    const allocator = std.testing.allocator;
    var client = try NatsClient.init(allocator, .{});
    defer client.deinit();

    try std.testing.expect(!client.connected);
    try std.testing.expectEqual(@as(u64, 1), client.next_sid);
}

test "channel subscription" {
    const allocator = std.testing.allocator;
    var ch = try ChannelSubscription.init(allocator, 1, "test.subject", 3);
    defer ch.deinit();

    try std.testing.expectEqual(@as(usize, 0), ch.pending());
    try std.testing.expect(ch.next() == null);

    // Push messages
    ch.push(.{
        .subject = try allocator.dupe(u8, "test.subject"),
        .reply_to = null,
        .payload = try allocator.dupe(u8, "msg1"),
        .sid = 1,
        .allocator = allocator,
    });

    try std.testing.expectEqual(@as(usize, 1), ch.pending());

    var msg = ch.next().?;
    defer msg.deinit();
    try std.testing.expectEqualStrings("msg1", msg.payload);
    try std.testing.expectEqual(@as(usize, 0), ch.pending());
}

test "channel subscription max pending" {
    const allocator = std.testing.allocator;
    var ch = try ChannelSubscription.init(allocator, 1, "test", 2);
    defer ch.deinit();

    // Push 3 messages — oldest should be dropped
    ch.push(.{
        .subject = try allocator.dupe(u8, "t"),
        .reply_to = null,
        .payload = try allocator.dupe(u8, "first"),
        .sid = 1,
        .allocator = allocator,
    });
    ch.push(.{
        .subject = try allocator.dupe(u8, "t"),
        .reply_to = null,
        .payload = try allocator.dupe(u8, "second"),
        .sid = 1,
        .allocator = allocator,
    });
    ch.push(.{
        .subject = try allocator.dupe(u8, "t"),
        .reply_to = null,
        .payload = try allocator.dupe(u8, "third"),
        .sid = 1,
        .allocator = allocator,
    });

    try std.testing.expectEqual(@as(usize, 2), ch.pending());

    var msg1 = ch.next().?;
    defer msg1.deinit();
    try std.testing.expectEqualStrings("second", msg1.payload); // "first" was dropped

    var msg2 = ch.next().?;
    defer msg2.deinit();
    try std.testing.expectEqualStrings("third", msg2.payload);
}

var test_now: i64 = 0;
fn testClock() i64 {
    test_now += 1;
    return test_now;
}

test "a request waits its timeout, on an inbox of its own" {
    const allocator = std.testing.allocator;
    var subjects: [2][39]u8 = undefined;
    for (&subjects) |*subject| {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        var client = try NatsClient.init(allocator, .{});
        defer client.deinit();
        client.fd = fds[0];
        client.connected = true;
        client.clock = testClock;

        test_now = 0;
        try std.testing.expectError(error.Timeout, client.request("svc", "hi", 250));
        // One reading sets the deadline, one ends the wait.
        try std.testing.expectEqual(251, test_now);

        var sent: [256]u8 = undefined;
        const n: usize = @intCast(std.c.recv(fds[1], &sent, sent.len, 0));
        try std.testing.expect(std.mem.startsWith(u8, sent[0..n], "SUB _INBOX."));
        @memcpy(subject, sent[4..][0..39]);
        for (subject[7..]) |c| try std.testing.expect(std.ascii.isHex(c));
    }
    try std.testing.expect(!std.mem.eql(u8, &subjects[0], &subjects[1]));
}

test "no request goes out without random bytes for its inbox" {
    try random.expectRefusal(struct {
        fn run() !void {
            var client = try NatsClient.init(std.heap.page_allocator, .{});
            _ = try client.request("svc", "hi", 1);
        }
    }.run);
}

/// A client whose server is the other end of a socket pair.
const Pair = struct {
    client: NatsClient,
    peer: std.c.fd_t,

    fn init() !Pair {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        var client = try NatsClient.init(std.testing.allocator, .{});
        try socket.setNonblocking(fds[0]);
        socket.refuseSignal(fds[0]);
        socket.refuseSignal(fds[1]);
        client.fd = fds[0];
        client.connected = true;
        return .{ .client = client, .peer = fds[1] };
    }

    fn deinit(p: *Pair) void {
        p.client.deinit();
        if (p.peer >= 0) _ = std.c.close(p.peer);
    }

    fn say(p: *Pair, text: []const u8) !void {
        try std.testing.expectEqual(@as(isize, @intCast(text.len)), std.c.send(p.peer, text.ptr, text.len, 0));
    }
};

test "the end of the connection is noticed" {
    var p = try Pair.init();
    defer p.deinit();
    try p.say("-ERR 'Authorization Violation'\r\n");
    _ = std.c.close(p.peer);
    p.peer = -1;
    for (0..3) |_| {
        p.client.poll() catch |err| {
            try std.testing.expectEqual(error.ConnectionClosed, err);
            return try std.testing.expect(!p.client.connected);
        };
    }
    return error.NotNoticed;
}

test "what is not the protocol ends the connection" {
    for ([_][]const u8{ "HTTP/1.1 400\r\n", "MSG a 1 99999999999999999999\r\n", "MSG a 1 1\r\nxyz", "HMSG a 1 9 3\r\n" }) |text| {
        var p = try Pair.init();
        defer p.deinit();
        try p.say(text);
        try std.testing.expectError(error.ProtocolError, p.client.poll());
        try std.testing.expect(!p.client.connected);
    }
}

test "a message with headers arrives" {
    var p = try Pair.init();
    defer p.deinit();
    const ch = try p.client.subscribeChannel("a", 4);
    try p.say("HMSG a 1 12 17\r\nNATS/1.0\r\n\r\nhello\r\n");
    try p.client.poll();
    var msg = ch.next() orelse return error.NoMessage;
    defer msg.deinit();
    try std.testing.expectEqualStrings("hello", msg.payload);
}

test "what cannot be said is refused, and nothing is sent" {
    var p = try Pair.init();
    defer p.deinit();
    try std.testing.expectError(error.InvalidSubject, p.client.subscribeChannel("a b", 1));
    try std.testing.expectError(error.InvalidSubject, p.client.subscribeChannel("", 1));
    try std.testing.expectError(error.InvalidSubject, p.client.publish("a\r\nPUB b 0", "x"));
    try std.testing.expectError(error.InvalidSubject, p.client.publishWithReply("a", "b c", "x"));
    try std.testing.expectEqual(0, p.client.subscriptions.count());
    var buf: [10]u8 = undefined;
    try std.testing.expect(std.c.recv(p.peer, &buf, buf.len, std.c.MSG.DONTWAIT) < 0);
}

test "long subjects and payloads go out whole" {
    var p = try Pair.init();
    defer p.deinit();
    const subject: [1000]u8 = @splat('s');
    _ = try p.client.subscribeChannel(&subject, 1);
    const payload: [70_000]u8 = @splat('p');
    // The system takes 8 KiB on macOS while nobody reads.
    var buf: [1008 + 70_015]u8 = undefined;
    const reader = try std.Thread.spawn(.{}, readAll, .{ p.peer, &buf });
    const published = p.client.publish("a", &payload);
    if (published) |_| {} else |_| _ = std.c.shutdown(p.client.fd, std.c.SHUT.RDWR);
    reader.join();
    try published;
    const n = buf.len;
    try std.testing.expectEqualStrings("SUB " ++ subject ++ " 1\r\n" ++ "PUB a 70000\r\n" ++ payload ++ "\r\n", buf[0..n]);
}

fn readAll(fd: std.c.fd_t, into: []u8) void {
    var n: usize = 0;
    while (n < into.len) {
        const got = std.c.recv(fd, into[n..].ptr, into.len - n, 0);
        if (got <= 0) return;
        n += @intCast(got);
    }
}

/// Takes a little at a time, for three seconds at most.
fn readSlowly(fd: std.c.fd_t, stop: *std.atomic.Value(bool)) void {
    var buf: [512]u8 = undefined;
    const end = monotonicMs() + 3000;
    while (!stop.load(.acquire) and monotonicMs() < end) {
        if (std.c.recv(fd, &buf, buf.len, std.c.MSG.DONTWAIT) == 0) return;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 20_000_000 }, null);
    }
    // Lets go of a sender that waits without an end.
    _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
}

test "a server that takes little or nothing doesn't hold the client" {
    const payload: [100_000]u8 = @splat('p');
    var p = try Pair.init();
    defer p.deinit();
    p.client.config.timeout_ms = 100;
    // So that there is room again after every few reads.
    const room: c_int = 8192;
    try std.testing.expectEqual(0, std.c.setsockopt(p.client.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &room, @sizeOf(c_int)));
    var stop: std.atomic.Value(bool) = .init(false);
    const reader = try std.Thread.spawn(.{}, readSlowly, .{ p.peer, &stop });
    defer {
        stop.store(true, .release);
        reader.join();
    }
    const before = monotonicMs();
    for (0..20) |_| p.client.publish("a", &payload) catch |err| {
        try std.testing.expectEqual(error.SendFailed, err);
        break;
    } else return error.TookAll;
    const took = monotonicMs() - before;
    // It was given its time, and no more.
    try std.testing.expect(took >= 100 and took < 2900);
    // The rest of a broken command would be taken for another.
    try std.testing.expectError(error.NotConnected, p.client.poll());
}

test "connecting ends when nobody accepts" {
    const listener = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    try std.testing.expect(listener >= 0);
    defer _ = std.c.close(listener);
    var addr: std.c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    try std.testing.expectEqual(0, std.c.bind(listener, @ptrCast(&addr), len));
    try std.testing.expectEqual(0, std.c.getsockname(listener, @ptrCast(&addr), &len));
    try std.testing.expectEqual(0, std.c.listen(listener, 1));
    // The first ones wait to be accepted, the later ones to be heard at all.
    var clients: [8]NatsClient = undefined;
    for (&clients) |*c| c.* = try .init(std.testing.allocator, .{ .port = std.mem.bigToNative(u16, addr.port), .timeout_ms = 100 });
    defer for (&clients) |*c| c.deinit();
    for (&clients) |*c| {
        const before = monotonicMs();
        if (c.connect()) |_| return error.Connected else |_| {}
        try std.testing.expect(monotonicMs() - before < 2000);
        try std.testing.expect(!c.connected);
    }
}

test "a channel that holds nothing holds one" {
    var p = try Pair.init();
    defer p.deinit();
    const ch = try p.client.subscribeChannel("a", 0);
    try p.say("MSG a 1 1\r\nx\r\nMSG a 1 1\r\ny\r\n");
    try p.client.poll();
    var msg = ch.next().?;
    defer msg.deinit();
    try std.testing.expectEqualStrings("y", msg.payload);
}

test "a request that nobody answers ends at once" {
    var p = try Pair.init();
    defer p.deinit();
    try p.say("HMSG a 1 16 16\r\nNATS/1.0 503\r\n\r\n\r\n");
    try std.testing.expectError(error.NoResponders, p.client.request("svc", "hi", 5000));
}

test "nothing is made and nothing lost when memory ends" {
    for (0..200) |fail_at| {
        var p = try Pair.init();
        defer p.deinit();
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        p.client.allocator = failing.allocator();
        try p.say("HMSG a 1 12 17 \r\nNATS/1.0\r\n\r\nhello\r\n");
        const ch = p.client.subscribeChannel("a", 1) catch continue;
        p.client.poll() catch continue;
        var msg = ch.next() orelse continue;
        msg.deinit();
        return;
    }
    return error.NeverEnough;
}
