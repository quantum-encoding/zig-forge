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
const crypto = std.crypto;
const tls = crypto.tls;

/// WebSocket client for connecting to wss:// or ws:// endpoints
pub const Client = struct {
    allocator: Allocator,
    io_threaded: *Io.Threaded,
    http_client: http.Client,
    connection: ?*http.Client.Connection = null,
    state: ConnectionState = .connecting,
    host: []const u8 = "",
    path: []const u8 = "",
    sec_websocket_key: [24]u8 = undefined,
    /// Upper bound on a single incoming message payload. A server frame
    /// declaring more than this is rejected before allocating, defeating
    /// attacker-controlled memory-exhaustion DoS. Default 16 MiB.
    max_message_size: usize = 16 * 1024 * 1024,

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
        };
    }

    pub fn deinit(self: *Client) void {
        if (self.connection) |conn| {
            conn.closing = true;
            self.http_client.connection_pool.release(conn, self.io_threaded.io());
        }
        self.http_client.deinit();
        self.io_threaded.deinit();
        self.allocator.destroy(self.io_threaded);
        if (self.host.len > 0) self.allocator.free(self.host);
        if (self.path.len > 0) self.allocator.free(self.path);
    }

    /// Connect to a WebSocket URL and perform upgrade handshake
    pub fn connect(self: *Client, url: []const u8) !void {
        // Parse URL
        const parsed = try parseWsUrl(url);
        self.host = try self.allocator.dupe(u8, parsed.host);
        self.path = try self.allocator.dupe(u8, parsed.path);

        // Generate Sec-WebSocket-Key (16 random bytes, base64 encoded).
        // RFC 6455 §4.1 requires this nonce to be selected randomly from a
        // strong source of entropy — use the CSPRNG, not a clock-seeded PRNG.
        var random_bytes: [16]u8 = undefined;
        websocket.secureRandomBytes(&random_bytes);
        _ = std.base64.standard.Encoder.encode(&self.sec_websocket_key, &random_bytes);

        // Convert wss:// to https:// for the HTTP upgrade request
        var https_url_buf: [2048]u8 = undefined;
        const https_url = blk: {
            if (std.mem.startsWith(u8, url, "wss://")) {
                const rest = url[6..];
                const len = std.fmt.bufPrint(&https_url_buf, "https://{s}", .{rest}) catch return error.UrlTooLong;
                break :blk https_url_buf[0..len.len];
            } else if (std.mem.startsWith(u8, url, "ws://")) {
                const rest = url[5..];
                const len = std.fmt.bufPrint(&https_url_buf, "http://{s}", .{rest}) catch return error.UrlTooLong;
                break :blk https_url_buf[0..len.len];
            } else {
                break :blk url;
            }
        };

        const uri = try std.Uri.parse(https_url);

        // Create HTTP request with WebSocket upgrade headers
        var req = self.http_client.request(.GET, uri, .{
            .redirect_behavior = .not_allowed,
            .extra_headers = &[_]http.Header{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Connection", .value = "Upgrade" },
                .{ .name = "Sec-WebSocket-Key", .value = &self.sec_websocket_key },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
            },
        }) catch |err| {
            std.debug.print("WebSocket: Failed to create request: {any}\n", .{err});
            return err;
        };
        errdefer req.deinit();

        // Send the upgrade request (GET has no body)
        req.sendBodiless() catch |err| {
            std.debug.print("WebSocket: Failed to send request: {any}\n", .{err});
            return err;
        };

        // Receive response head
        const response = req.receiveHead(&.{}) catch |err| {
            std.debug.print("WebSocket: Failed to receive response: {any}\n", .{err});
            return err;
        };

        // Check for 101 Switching Protocols
        if (response.head.status != .switching_protocols) {
            std.debug.print("WebSocket: Server returned {any} instead of 101\n", .{response.head.status});
            return error.UpgradeFailed;
        }

        // RFC 6455 §4.1: the client MUST fail the connection unless the
        // response carries `Upgrade: websocket`, `Connection: Upgrade`, and a
        // `Sec-WebSocket-Accept` whose value is the base64(SHA1(key + GUID)).
        // A bare 101 (proxy confusion / request smuggling) is NOT sufficient.
        var saw_upgrade = false;
        var saw_connection = false;
        var accept_ok = false;
        var it = response.head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Upgrade")) {
                if (std.ascii.eqlIgnoreCase(header.value, "websocket")) saw_upgrade = true;
            } else if (std.ascii.eqlIgnoreCase(header.name, "Connection")) {
                // May be a comma-separated token list (e.g. "keep-alive, Upgrade").
                var tokens = std.mem.tokenizeAny(u8, header.value, ", \t");
                while (tokens.next()) |tok| {
                    if (std.ascii.eqlIgnoreCase(tok, "upgrade")) saw_connection = true;
                }
            } else if (std.ascii.eqlIgnoreCase(header.name, "Sec-WebSocket-Accept")) {
                accept_ok = Handshake.validate(self.allocator, &self.sec_websocket_key, header.value) catch false;
            }
        }
        if (!saw_upgrade or !saw_connection or !accept_ok) {
            std.debug.print("WebSocket: handshake validation failed (upgrade={}, connection={}, accept={})\n", .{ saw_upgrade, saw_connection, accept_ok });
            return error.HandshakeFailed;
        }

        // Keep the connection alive for WebSocket communication
        self.connection = req.connection;
        req.connection = null; // Prevent request from closing the connection

        self.state = .open;
        std.debug.print("WebSocket: Connected to {s}\n", .{self.host});
    }

    /// Send a text message
    pub fn sendText(self: *Client, message: []const u8) !void {
        try self.sendFrame(.text, message);
    }

    /// Send a binary message
    pub fn sendBinary(self: *Client, data: []const u8) !void {
        try self.sendFrame(.binary, data);
    }

    /// Send a WebSocket frame
    fn sendFrame(self: *Client, opcode: Opcode, payload: []const u8) !void {
        if (self.state != .open) return error.ConnectionNotOpen;
        const conn = self.connection orelse return error.ConnectionNotOpen;

        // Create masked frame (client must mask)
        var frame = try Frame.initMasked(self.allocator, true, opcode, payload);
        defer frame.deinit(self.allocator);

        const frame_bytes = try frame.toBytes(self.allocator);
        defer self.allocator.free(frame_bytes);

        // Write to connection
        const writer = conn.writer();
        writer.writeAll(frame_bytes) catch |err| {
            std.debug.print("WebSocket: Write error: {any}\n", .{err});
            return error.WriteFailed;
        };
        conn.flush() catch {};
    }

    /// Receive a message (blocks until message received)
    pub fn receive(self: *Client) !?Message {
        if (self.state != .open) return null;
        const conn = self.connection orelse return null;

        var reader = conn.reader();

        // Iterative frame loop: ping/pong are handled inline and we continue
        // to the next frame rather than recursing, so a server streaming an
        // unbounded flood of control frames cannot grow the stack.
        while (true) {
            // Read frame header (at least 2 bytes)
            var header_buf: [14]u8 = undefined; // Max header size
            reader.readSliceAll(header_buf[0..2]) catch |err| {
                if (err == error.EndOfStream) {
                    self.state = .closed;
                    return null;
                }
                return err;
            };

            // Parse minimal header
            const byte1 = header_buf[0];
            const byte2 = header_buf[1];

            const fin = (byte1 & 0x80) != 0;
            const opcode_val = byte1 & 0x0F;
            const opcode: Opcode = switch (opcode_val) {
                0x0 => .continuation,
                0x1 => .text,
                0x2 => .binary,
                0x8 => .close,
                0x9 => .ping,
                0xA => .pong,
                else => return error.InvalidOpcode,
            };

            const masked = (byte2 & 0x80) != 0;
            var payload_len: u64 = byte2 & 0x7F;

            // Extended payload length
            if (payload_len == 126) {
                reader.readSliceAll(header_buf[2..4]) catch return error.ReadFailed;
                payload_len = std.mem.readInt(u16, header_buf[2..4], .big);
            } else if (payload_len == 127) {
                reader.readSliceAll(header_buf[2..10]) catch return error.ReadFailed;
                payload_len = std.mem.readInt(u64, header_buf[2..10], .big);
            }

            // Bound the attacker-controlled length BEFORE allocating. This
            // both defeats memory-exhaustion DoS and keeps the @intCast below
            // in range on 32-bit targets (where usize < u64).
            if (payload_len > self.max_message_size) return error.MessageTooBig;

            // Masking key (if present)
            var masking_key: ?[4]u8 = null;
            if (masked) {
                var key: [4]u8 = undefined;
                reader.readSliceAll(&key) catch return error.ReadFailed;
                masking_key = key;
            }

            // Read payload
            const payload = try self.allocator.alloc(u8, @intCast(payload_len));
            errdefer self.allocator.free(payload);

            if (payload_len > 0) {
                reader.readSliceAll(payload) catch return error.ReadFailed;

                // Unmask if needed
                if (masking_key) |key| {
                    for (payload, 0..) |*byte, i| {
                        byte.* ^= key[i % 4];
                    }
                }
            }

            // Handle control frames
            if (opcode == .close) {
                self.state = .closing;
                // Send close response
                self.sendFrame(.close, &[_]u8{ 0x03, 0xe8 }) catch {}; // 1000 = normal
                self.state = .closed;
            } else if (opcode == .ping) {
                // Respond with pong, then read the next frame.
                self.sendFrame(.pong, payload) catch {};
                self.allocator.free(payload);
                continue;
            } else if (opcode == .pong) {
                // Ignore pong, read the next frame.
                self.allocator.free(payload);
                continue;
            }

            return Message{
                .opcode = opcode,
                .payload = payload,
                .fin = fin,
                .allocator = self.allocator,
            };
        }
    }

    /// Close the connection gracefully
    pub fn close(self: *Client) void {
        if (self.state == .closed) return;

        // Send close frame
        self.sendFrame(.close, &[_]u8{ 0x03, 0xe8 }) catch {}; // 1000 = normal closure

        if (self.connection) |conn| {
            conn.closing = true;
            self.http_client.connection_pool.release(conn, self.io_threaded.io());
            self.connection = null;
        }

        self.state = .closed;
    }

    pub fn isOpen(self: *const Client) bool {
        return self.state == .open;
    }
};

/// Received WebSocket message
pub const Message = struct {
    opcode: Opcode,
    payload: []u8,
    fin: bool,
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

/// Parsed WebSocket URL
const ParsedWsUrl = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
    use_tls: bool,
};

fn parseWsUrl(url: []const u8) !ParsedWsUrl {
    var use_tls = true;
    var rest = url;

    if (std.mem.startsWith(u8, url, "wss://")) {
        rest = url[6..];
        use_tls = true;
    } else if (std.mem.startsWith(u8, url, "ws://")) {
        rest = url[5..];
        use_tls = false;
    } else {
        return error.InvalidProtocol;
    }

    // Find path
    var host_end: usize = rest.len;
    for (rest, 0..) |c, i| {
        if (c == '/') {
            host_end = i;
            break;
        }
    }

    const host_part = rest[0..host_end];
    var host = host_part;
    var port: u16 = if (use_tls) 443 else 80;

    // Check for port
    if (std.mem.indexOf(u8, host_part, ":")) |colon| {
        host = host_part[0..colon];
        port = std.fmt.parseInt(u16, host_part[colon + 1 ..], 10) catch return error.InvalidPort;
    }

    const path = if (host_end < rest.len) rest[host_end..] else "/";

    return ParsedWsUrl{
        .host = host,
        .port = port,
        .path = path,
        .use_tls = use_tls,
    };
}

// Tests
test "URL parsing wss" {
    const parsed = try parseWsUrl("wss://example.com/path?key=value");
    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(@as(u16, 443), parsed.port);
    try std.testing.expectEqualStrings("/path?key=value", parsed.path);
    try std.testing.expect(parsed.use_tls);
}

test "URL parsing ws with port" {
    const parsed = try parseWsUrl("ws://localhost:8080/ws");
    try std.testing.expectEqualStrings("localhost", parsed.host);
    try std.testing.expectEqual(@as(u16, 8080), parsed.port);
    try std.testing.expectEqualStrings("/ws", parsed.path);
    try std.testing.expect(!parsed.use_tls);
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
            const accept = try Handshake.generateAccept(std.testing.allocator, &key);
            defer std.testing.allocator.free(accept);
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
