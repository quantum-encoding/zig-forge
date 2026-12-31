// WebSocket Client - Connects to WSS/WS endpoints
// Uses Zig's std.Io for TLS connections and zig_websocket for framing

const std = @import("std");
const websocket = @import("websocket.zig");
const Frame = websocket.Frame;
const Opcode = websocket.Opcode;
const Handshake = websocket.Handshake;
const ConnectionState = websocket.ConnectionState;

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that zig_websocket needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;
const http = std.http;

/// WebSocket client for connecting to wss:// or ws:// endpoints. One thread at a time: `receive`
/// also sends, to answer pings and the server's close.
pub const Client = struct {
    allocator: Allocator,
    io_threaded: *Io.Threaded,
    http_client: http.Client,
    connection: ?*http.Client.Connection = null,
    protocol: websocket.Connection,
    state: ConnectionState = .connecting,
    /// Upper bound on an incoming message, in however many frames it comes. Refused before
    /// room is made for it.
    max_message_size: usize = 16 * 1024 * 1024,
    /// For a whole `connect`, a whole send, and each `receive` until it has its message; pings do
    /// not extend it. Then `error.Timeout`, and the connection is closed. 0 waits for ever.
    timeout_ms: u64 = 0,

    pub fn init(allocator: Allocator) !Client {
        const io_threaded = try allocator.create(Io.Threaded);
        io_threaded.* = Io.Threaded.init(allocator, .{
            .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
        });

        return .{
            .allocator = allocator,
            .io_threaded = io_threaded,
            .http_client = http.Client{
                .allocator = allocator,
                .io = io_threaded.io(),
            },
            .protocol = .init(allocator, false),
        };
    }

    pub fn deinit(self: *Client) void {
        self.drop();
        self.protocol.deinit();
        self.http_client.deinit();
        self.io_threaded.deinit();
        self.allocator.destroy(self.io_threaded);
    }

    /// Connect to a WebSocket URL and perform upgrade handshake
    pub fn connect(self: *Client, url: []const u8) !void {
        return self.within(connectNow, .{ self, url });
    }

    fn connectNow(self: *Client, url: []const u8) !void {
        if (self.state != .connecting) return error.AlreadyConnected;
        const uri = try httpUri(url);

        // RFC 6455 §4.1 requires this nonce to be selected randomly from a strong source of
        // entropy.
        var random_bytes: [16]u8 = undefined;
        websocket.secureRandomBytes(&random_bytes);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &random_bytes);

        var req = try self.http_client.request(.GET, uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = &[_]http.Header{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Sec-WebSocket-Key", .value = &key },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
            },
        });
        defer req.deinit();
        // What was said for a WebSocket is nothing for the next request.
        errdefer if (req.connection) |c| {
            c.closing = true;
        };

        try req.sendBodiless();
        const response = try req.receiveHead(&.{});
        if (response.head.status != .switching_protocols) return error.UpgradeFailed;
        if (!answers(response.head, &key)) return error.HandshakeFailed;

        self.connection = req.connection;
        req.connection = null; // ours from here on
        self.protocol.max_message_size = self.max_message_size;
        self.protocol.state = .open;
        self.state = .open;
    }

    /// RFC 6455 §4.1: all that a server's answer needs, and nothing that we did not ask for. A
    /// 101 alone may come from a server that takes the frames for something else.
    fn answers(head: http.Client.Response.Head, key: *const [24]u8) bool {
        var upgrade = false;
        var connection = false;
        var accept: usize = 0;
        var it = head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Upgrade")) {
                if (!std.ascii.eqlIgnoreCase(header.value, "websocket")) return false;
                upgrade = true;
            } else if (std.ascii.eqlIgnoreCase(header.name, "Connection")) {
                var tokens = std.mem.tokenizeAny(u8, header.value, ", \t");
                while (tokens.next()) |tok| {
                    if (std.ascii.eqlIgnoreCase(tok, "upgrade")) connection = true;
                }
            } else if (std.ascii.eqlIgnoreCase(header.name, "Sec-WebSocket-Accept")) {
                if (!Handshake.matches(key, header.value)) return false;
                accept += 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "Sec-WebSocket-Extensions") or
                std.ascii.eqlIgnoreCase(header.name, "Sec-WebSocket-Protocol")) return false;
        }
        return upgrade and connection and accept == 1;
    }

    /// Send a text message
    pub fn sendText(self: *Client, message: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(message)) return error.InvalidUtf8;
        try self.within(sendMessage, .{ self, .text, message });
    }

    /// Send a binary message
    pub fn sendBinary(self: *Client, data: []const u8) !void {
        try self.within(sendMessage, .{ self, .binary, data });
    }

    fn sendMessage(self: *Client, opcode: Opcode, payload: []const u8) !void {
        if (self.state != .open) return error.ConnectionNotOpen;
        // Create masked frame (client must mask)
        var frame = try Frame.initMasked(self.allocator, true, opcode, payload);
        defer frame.deinit(self.allocator);
        try self.sendFrame(&frame);
    }

    fn sendFrame(self: *Client, frame: *const Frame) !void {
        const conn = self.connection orelse return error.ConnectionNotOpen;
        const frame_bytes = try frame.toBytes(self.allocator);
        defer self.allocator.free(frame_bytes);
        errdefer self.drop(); // half a frame may be out
        conn.writer().writeAll(frame_bytes) catch return error.WriteFailed;
        conn.flush() catch return error.WriteFailed;
    }

    fn sendClose(self: *Client, code: u16) !void {
        if (self.protocol.close_sent) return;
        var frame = try self.protocol.createCloseFrame(code, "");
        defer frame.deinit(self.allocator);
        try self.sendFrame(&frame);
    }

    /// Ends the connection below.
    fn drop(self: *Client) void {
        self.state = .closed;
        const conn = self.connection orelse return;
        conn.closing = true;
        self.http_client.connection_pool.release(conn, self.io_threaded.io());
        self.connection = null;
    }

    /// Waits for a whole message, or the server's close, which is a message too and is answered.
    /// Null once the connection is closed. After an error the connection is closed, and the
    /// server told why if it broke a rule.
    pub fn receive(self: *Client) !?Message {
        return self.within(receiveNow, .{self});
    }

    fn receiveNow(self: *Client) !?Message {
        if (self.state != .open) return null;
        return self.nextMessage() catch |err| {
            if (self.connection != null and err != error.ReadFailed) self.sendClose(@intFromEnum(websocket.closeCodeOf(err))) catch {};
            self.drop();
            return err;
        };
    }

    fn nextMessage(self: *Client) !?Message {
        const reader = self.connection.?.reader();
        while (true) {
            var head: [websocket.max_header]u8 = undefined;
            reader.readSliceAll(head[0..2]) catch |err| switch (err) {
                error.EndOfStream => {
                    self.drop();
                    return null;
                },
                else => return error.ReadFailed,
            };
            const len = websocket.FrameHeader.length(head[0..2].*);
            reader.readSliceAll(head[2..len]) catch return error.ReadFailed;
            const header = (try websocket.FrameHeader.fromBytes(head[0..len])).header;
            try self.protocol.checkHeader(header);

            const payload = try self.allocator.alloc(u8, @intCast(header.payload_len));
            var kept = false;
            defer if (!kept) self.allocator.free(payload);
            reader.readSliceAll(payload) catch return error.ReadFailed;
            // `checkHeader` lets no masked frame of a server through.
            try self.protocol.processFrame(&.{ .fin = header.fin, .opcode = header.opcode, .payload = payload });

            if (header.opcode == .close) {
                self.sendClose(self.protocol.close_code orelse @intFromEnum(websocket.CloseCode.normal_closure)) catch {};
                self.drop();
                kept = true;
                return .{ .opcode = .close, .payload = payload, .allocator = self.allocator };
            }
            if (self.protocol.getPendingPong()) |data| {
                defer self.allocator.free(data);
                try self.sendMessage(.pong, data);
            }
            if (try self.protocol.getMessage()) |m| return .{ .opcode = m.opcode, .payload = m.payload, .allocator = self.allocator };
        }
    }

    /// Says goodbye and closes, without waiting for the server's answer.
    pub fn close(self: *Client) void {
        if (self.state == .open) self.within(sendClose, .{ self, @intFromEnum(websocket.CloseCode.normal_closure) }) catch {};
        self.drop();
    }

    fn Within(comptime Result: type) type {
        const u = @typeInfo(Result).error_union;
        return (u.error_set || Io.ConcurrentError || Io.Cancelable || error{Timeout})!u.payload;
    }

    /// Runs `func` for at most `timeout_ms`. It has returned before this does.
    fn within(self: *Client, comptime func: anytype, args: anytype) Within(@TypeOf(@call(.auto, func, args))) {
        if (self.timeout_ms == 0) return @call(.auto, func, args);
        const Result = @TypeOf(@call(.auto, func, args));
        const Task = union(enum) { work: Result, timer: Io.Cancelable!void };
        const run = struct {
            fn work(a: @TypeOf(args)) Result {
                return @call(.auto, func, a);
            }
            fn timer(io: Io, ms: u64) Io.Cancelable!void {
                return io.sleep(.fromMilliseconds(@intCast(@min(ms, 365 * std.time.ms_per_day))), .awake);
            }
        };
        const io = self.io_threaded.io();
        var buffer: [2]Task = undefined;
        var select: Io.Select(Task) = .init(io, &buffer);
        // The timer first: without a thread for the second nothing has been sent yet.
        try select.concurrent(.timer, run.timer, .{ io, self.timeout_ms });
        select.concurrent(.work, run.work, .{args}) catch |err| {
            while (select.cancel()) |_| {}
            return err;
        };
        const first = select.await();
        // What was done while the time ran out still counts, and must not be lost.
        var done: ?Result = null;
        if (first) |task| switch (task) {
            .work => |result| done = result,
            .timer => {},
        } else |_| {}
        while (select.cancel()) |task| switch (task) {
            .work => |result| {
                if (result) |_| {
                    done = result;
                } else |_| {}
            },
            .timer => {},
        };
        if (done) |result| return result;
        _ = try first;
        return error.Timeout;
    }

    pub fn isOpen(self: *const Client) bool {
        return self.state == .open;
    }
};

/// A whole message, or the server's close
pub const Message = struct {
    opcode: Opcode,
    payload: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Message) void {
        self.allocator.free(self.payload);
    }

    pub fn isText(self: *const Message) bool {
        return self.opcode == .text;
    }

    pub fn isBinary(self: *const Message) bool {
        return self.opcode == .binary;
    }

    pub fn isClose(self: *const Message) bool {
        return self.opcode == .close;
    }

    /// Get payload as string (for text messages)
    pub fn text(self: *const Message) []const u8 {
        return self.payload;
    }
};

/// The URL as one for `http.Client`. RFC 6455 §3 has no fragments. A line break in it would add
/// lines to the request.
fn httpUri(url: []const u8) !std.Uri {
    for (url) |c| if (c <= ' ' or c >= 0x7f or c == '#') return error.InvalidUrl;
    var uri = try std.Uri.parse(url);
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "wss"))
        "https"
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "ws"))
        "http"
    else
        return error.InvalidProtocol;
    return uri;
}

// Tests
test "URLs" {
    const uri = try httpUri("wss://example.com/path?key=value");
    try std.testing.expectEqualStrings("https", uri.scheme);
    try std.testing.expectEqual(null, uri.port);
    try std.testing.expectEqualStrings("/path", uri.path.percent_encoded);
    try std.testing.expectEqual(8080, (try httpUri("ws://[::1]:8080/ws")).port.?);
    try std.testing.expectError(error.InvalidProtocol, httpUri("https://example.com/"));
    for ([_][]const u8{ "ws://a/x\r\nCookie:y", "ws://a\n/", "ws://a/ b", "ws://a/#b", "ws://a/\x7f" }) |bad|
        try std.testing.expectError(error.InvalidUrl, httpUri(bad));
}

test "the client connects, sends a message and closes" {
    const gpa = std.testing.allocator;
    const Server = struct {
        /// Answer the upgrade and return the first frame's masked bytes, unmasked, in `out`.
        fn serve(listener: *net.Server, io: Io, out: *[5]u8, failed: *bool) void {
            one(listener, io, out) catch {
                failed.* = true;
            };
        }
        fn one(listener: *net.Server, io: Io, out: *[5]u8) !void {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var in_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &in_buffer);
            var writer = stream.writer(io, &.{});
            var key: [24]u8 = undefined;
            while (true) {
                const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                if (line.len == 0) break;
                const name = "sec-websocket-key: ";
                if (std.ascii.startsWithIgnoreCase(line, name)) key = line[name.len..][0..24].*;
            }
            const accept = Handshake.acceptFor(&key);
            try writer.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
            const frame = try reader.interface.takeArray(2 + 4 + 5);
            for (out, frame[6..], 0..) |*to, byte, i| to.* = byte ^ frame[2 + i % 4];
        }
    };
    const io = std.testing.io;
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var got: [5]u8 = undefined;
    var failed = false;
    const thread = try std.Thread.spawn(.{}, Server.serve, .{ &listener, io, &got, &failed });
    {
        defer thread.join();
        var client: Client = try .init(gpa);
        defer client.deinit();
        var buf: [64]u8 = undefined;
        try client.connect(try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port}));
        try client.sendText("hello");
        client.close();
    }
    try std.testing.expect(!failed);
    try std.testing.expectEqualStrings("hello", &got);
}

/// Answer one request with an empty redirect and keep the connection open for `hold`.
fn serveRedirect(listener: *net.Server, io: Io, hold: Io.Duration) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &.{});
    while (true) if ((reader.interface.takeDelimiterInclusive('\n') catch return).len == 2) break;
    writer.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n") catch return;
    io.sleep(hold, .awake) catch {};
}

test "a redirect is refused at once, on a connection the server keeps open" {
    const io = std.testing.io;
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const thread = try std.Thread.spawn(.{}, serveRedirect, .{ &listener, io, Io.Duration.fromSeconds(3) });
    defer thread.join();
    var buf: [64]u8 = undefined;
    const start = Io.Timestamp.now(io, .awake);
    var client: Client = try .init(std.testing.allocator);
    defer client.deinit();
    const url = try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port});
    try std.testing.expectError(error.TooManyHttpRedirects, client.connect(url));
    try std.testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds < 2 * std.time.ns_per_s);
}

/// A server that answers the upgrade with `extra` lines, sends `frames` and keeps what comes back.
const Scripted = struct {
    listener: *net.Server,
    extra: []const u8 = "",
    accept: ?[]const u8 = null,
    /// The right Sec-WebSocket-Accept once more.
    twice: bool = false,
    frames: []const u8 = "",
    back: [64]u8 = undefined,
    back_len: usize = 0,

    /// `leave` hangs up after the frames.
    fn serve(s: *Scripted, io: Io, leave: bool) void {
        const stream = s.listener.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &.{});
        var key: [24]u8 = undefined;
        while (true) {
            const line = std.mem.trimEnd(u8, reader.interface.takeDelimiterInclusive('\n') catch return, "\r\n");
            if (line.len == 0) break;
            const name = "sec-websocket-key: ";
            if (std.ascii.startsWithIgnoreCase(line, name)) key = line[name.len..][0..24].*;
        }
        const accept = Handshake.acceptFor(&key);
        if (s.twice) writer.interface.print("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {s}\r\n", .{accept}) catch return;
        // In one piece: the first frames may come with the answer.
        writer.interface.print("{s}Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n{s}\r\n{s}", .{ if (s.twice) "" else "HTTP/1.1 101 Switching Protocols\r\n", s.accept orelse &accept, s.extra, s.frames }) catch return;
        if (leave) return;
        s.back_len = reader.interface.readSliceShort(&s.back) catch 0;
    }

    /// The frames we sent, unmasked: two bytes of header each, then the payload.
    fn sent(s: *Scripted, out: *[64]u8) []const u8 {
        var from: usize = 0;
        var n: usize = 0;
        while (from < s.back_len) {
            const len = s.back[from + 1] & 0x7f;
            const mask = s.back[from + 2 ..][0..4];
            out[n..][0..2].* = .{ s.back[from], len };
            for (s.back[from + 6 ..][0..len], 0..) |c, i| out[n + 2 + i] = c ^ mask[i % 4];
            from += 6 + @as(usize, len);
            n += 2 + @as(usize, len);
        }
        return out[0..n];
    }
};

test "what a server sends, and what it is told" {
    const io = std.testing.io;
    const Case = struct { frames: []const u8, first: anyerror!?[]const u8, back: []const u8 };
    for ([_]Case{
        // Whole messages, a ping answered between, and the close with its own code.
        .{ .frames = "\x01\x03Hel\x89\x02hi\x80\x02lo\x88\x02\x03\xe9", .first = "Hello", .back = "\x8a\x02hi\x88\x02\x03\xe9" },
        .{ .frames = "\x88\x00", .first = "", .back = "\x88\x02\x03\xe8" },
        .{ .frames = "\x81\x81\x00\x00\x00\x00a", .first = error.MaskedFrame, .back = "\x88\x02\x03\xea" },
        .{ .frames = "\x89\x7e\x00\x7e", .first = error.ControlFrameTooLarge, .back = "\x88\x02\x03\xea" },
        .{ .frames = "\x81\x01\xff", .first = error.InvalidUtf8, .back = "\x88\x02\x03\xef" },
        .{ .frames = "\x02\x01a\x00\x7f\x00\x00\x00\x00\x01\x00\x00\x00", .first = error.MessageTooLarge, .back = "\x88\x02\x03\xf1" },
        .{ .frames = "\x81\x05Hel", .first = error.ReadFailed, .back = "" },
        .{ .frames = "", .first = @as(?[]const u8, null), .back = "" },
    }) |c| {
        const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        var script: Scripted = .{ .listener = &listener, .frames = c.frames };
        // These two end by the server's own hanging up.
        const hangs_up = c.back.len == 0;
        const thread = try std.Thread.spawn(.{}, Scripted.serve, .{ &script, io, hangs_up });
        {
            defer thread.join();
            var client: Client = try .init(std.testing.allocator);
            defer client.deinit();
            var buf: [64]u8 = undefined;
            try client.connect(try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port}));
            if (client.receive()) |message| {
                const want = try c.first;
                try std.testing.expectEqual(want == null, message == null);
                if (message) |got| {
                    var m = got;
                    defer m.deinit();
                    try std.testing.expectEqualStrings(want.?, m.payload);
                    if (m.isText()) {
                        var end = (try client.receive()).?;
                        defer end.deinit();
                        try std.testing.expect(end.isClose());
                    }
                }
            } else |err| try std.testing.expectError(err, c.first);
            try std.testing.expect(!client.isOpen());
            try std.testing.expectEqual(null, try client.receive());
            try std.testing.expectError(error.ConnectionNotOpen, client.sendText("a"));
        }
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(c.back, script.sent(&out));
    }
}

test "an answer that is not the one to our upgrade" {
    const io = std.testing.io;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" },
        .{ "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n", null },
        .{ "Sec-WebSocket-Extensions: permessage-deflate\r\n", null },
        .{ "Sec-WebSocket-Protocol: chat\r\n", null },
        .{ "Upgrade: h2c\r\n", null },
        .{ "twice", null },
    }) |c| {
        const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        var script: Scripted = .{ .listener = &listener, .extra = if (std.mem.eql(u8, c[0], "twice")) "" else c[0], .twice = std.mem.eql(u8, c[0], "twice"), .accept = c[1] };
        const thread = try std.Thread.spawn(.{}, Scripted.serve, .{ &script, io, false });
        defer thread.join();
        var client: Client = try .init(std.testing.allocator);
        defer client.deinit();
        var buf: [64]u8 = undefined;
        try std.testing.expectError(error.HandshakeFailed, client.connect(try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port})));
    }
}

test "a server that says nothing, or only a part, is given up" {
    const io = std.testing.io;
    for ([_][]const u8{ "", "\x81", "\x81\x05Hel", "\x01\x03Hel\x89\x02hi" }) |frames| {
        const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        // A whole message comes first: the time is each call's own.
        var both: [32]u8 = undefined;
        var script: Scripted = .{ .listener = &listener, .frames = try std.fmt.bufPrint(&both, "\x81\x02hi{s}", .{frames}) };
        const thread = try std.Thread.spawn(.{}, Scripted.serve, .{ &script, io, false });
        defer thread.join();
        var client: Client = try .init(std.testing.allocator);
        defer client.deinit();
        client.timeout_ms = 5000;
        var buf: [64]u8 = undefined;
        try client.connect(try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port}));
        var hi = (try client.receive()).?;
        defer hi.deinit();
        try std.testing.expectEqualStrings("hi", hi.payload);
        try std.testing.expect(client.isOpen());
        client.timeout_ms = 200;
        const start = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.Timeout, client.receive());
        const waited = start.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds;
        try std.testing.expect(waited >= 200 * std.time.ns_per_ms and waited < 3 * std.time.ns_per_s);
        try std.testing.expect(!client.isOpen());
        try std.testing.expectEqual(null, try client.receive());
    }
}

test "a server that does not answer the upgrade is given up" {
    const io = std.testing.io;
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    // The system takes the connection; nobody reads it.
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var client: Client = try .init(std.testing.allocator);
    defer client.deinit();
    client.timeout_ms = 200;
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/x", .{listener.socket.address.ip4.port});
    try std.testing.expectError(error.Timeout, client.connect(url));
    try std.testing.expect(!client.isOpen());
}
