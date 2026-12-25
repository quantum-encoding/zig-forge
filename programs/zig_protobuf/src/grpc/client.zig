//! A blocking gRPC client over one connection, for one thread. Several calls can be open at
//! once: whatever waits for one of them moves them all.

const std = @import("std");
const http2 = @import("http2");
const protobuf = @import("protobuf");
const channel = @import("channel.zig");
const metadata = @import("metadata.zig");
const status_mod = @import("status.zig");
const Stream = @import("stream.zig").Stream;
const Pump = @import("stream.zig").Pump;

const Allocator = std.mem.Allocator;
const Entry = metadata.Entry;
const Status = status_mod.Status;

pub const Error = channel.SendError || channel.OpenError || error{
    /// The call ended with another status than OK: see `status`.
    CallFailed,
};

pub const Options = struct {
    /// Host or host:port, as the server knows itself.
    authority: []const u8,
    /// "https" over TLS.
    scheme: []const u8 = "http",
    user_agent: []const u8 = "grpc-zig",
    channel: channel.Options = .{},
    /// For responses. `strings` has no effect.
    decode: protobuf.DecodeOptions = .{},
    /// The connection is given up when the server takes nothing of what is sent for this long.
    write_timeout_ms: u64 = 60_000,
};

pub const CallOptions = struct {
    metadata: []const Entry = &.{},
    /// From now. Without one a call waits for as long as the server takes.
    timeout_ms: ?u64 = null,
};

pub const Client = struct {
    channel: channel.Channel,
    stream: Stream,
    options: Options,
    pump: Pump = .{},
    /// Of the last call of `unary`; its message is in `last_message`.
    status: Status = .{},
    last_message: [512]u8 = undefined,

    /// Must stay where it is once a call has begun.
    pub fn init(gpa: Allocator, stream: Stream, options: Options, clock: http2.Clock) Allocator.Error!Client {
        return .{ .channel = try .init(gpa, .client, options.channel, clock), .stream = stream, .options = options };
    }

    pub fn deinit(c: *Client) void {
        c.channel.deinit();
        c.* = undefined;
    }

    /// One request, one response, which lives in `arena`.
    pub fn unary(c: *Client, comptime M: type, arena: Allocator, request: M.Request, options: CallOptions) Error!M.Response {
        comptime std.debug.assert(M.kind == .unary);
        c.status = .{};
        var call = try c.start(M, options);
        defer call.close();
        errdefer c.keep(call.raw.status orelse .{ .code = .internal, .message = "no memory, or a message that is not valid" });
        call.send(request) catch |err| if (err != error.CallOver) return err;
        return call.only(arena);
    }

    fn keep(c: *Client, s: Status) void {
        const n = @min(s.message.len, c.last_message.len);
        @memcpy(c.last_message[0..n], s.message[0..n]);
        c.status = .{ .code = s.code, .message = c.last_message[0..n] };
    }

    /// Begins a call of any kind. `close` it in the end, before the client goes.
    pub fn start(c: *Client, comptime M: type, options: CallOptions) Error!Call(M) {
        const target: channel.Target = .{ .authority = c.options.authority, .scheme = c.options.scheme, .user_agent = c.options.user_agent };
        return .{ .client = c, .raw = try c.channel.open(target, M.path, options.metadata, options.timeout_ms) };
    }

    /// Sends all there is, and hears the server meanwhile: whether it said anything. The end of
    /// the connection shows in the status of the calls.
    fn flush(c: *Client) Allocator.Error!bool {
        var heard = false;
        while (!c.channel.lost) {
            const busy = c.pump.push(c.stream, &c.channel, c.options.write_timeout_ms) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => {
                    try c.channel.lose();
                    return true;
                },
            };
            if (try c.hear(busy orelse return heard)) heard = true;
        }
        return heard;
    }

    /// Whether something came, or a deadline passed.
    fn hear(c: *Client, most_ms: ?u64) Allocator.Error!bool {
        const ch = &c.channel;
        const left = if (ch.nextDeadline()) |d| d -| ch.now() else null;
        const wait = if (most_ms) |m| @min(m, left orelse m) else left;
        var buf: [16384]u8 = undefined;
        const n = c.pump.read(c.stream, &buf, wait) catch |err| switch (err) {
            error.Timeout => {
                try ch.expire();
                return left != null and wait.? == left.?;
            },
            error.ReadFailed => 0,
        };
        if (n == 0) try ch.lose() else try ch.receive(buf[0..n]);
        return true;
    }

    /// Sends, and waits for something to arrive or a deadline to pass.
    fn step(c: *Client) Allocator.Error!void {
        try c.channel.expire();
        // What the caller waits for may have come while sending.
        if (try c.flush() or c.channel.lost) return;
        _ = try c.hear(null);
        // Room that was given back, and answers to PING.
        _ = try c.flush();
    }
};

pub fn Call(comptime M: type) type {
    return struct {
        client: *Client,
        raw: *channel.Call,

        const Self = @This();

        /// Waits while more than `max_queued` octets are waiting. `CallOver`: the server has
        /// ended the call, and `receive` tells how.
        pub fn send(c: *Self, request: M.Request) Error!void {
            try c.raw.send(request);
            _ = try c.client.flush();
            while (c.raw.status == null and !c.raw.ready()) try c.client.step();
        }

        /// No more requests.
        pub fn endSend(c: *Self) Error!void {
            c.raw.endSend();
            _ = try c.client.flush();
        }

        /// The next response, in `arena`; null when the call is over with status OK.
        pub fn receive(c: *Self, arena: Allocator) Error!?M.Response {
            while (true) {
                if (try c.raw.take()) |bytes| {
                    // The caller may not take another for long.
                    defer c.raw.tidy();
                    var o = c.client.options.decode;
                    o.strings = .copy;
                    return protobuf.decode(M.Response, arena, bytes, o) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        c.raw.status = null;
                        const limit = err == error.MemoryLimit;
                        try c.client.channel.fail(c.raw, if (limit) .resource_exhausted else .internal, if (limit) "the response takes too much memory" else "the response is not a valid message");
                        return error.CallFailed;
                    };
                }
                if (c.raw.status) |s| return if (s.code == .ok) null else error.CallFailed;
                try c.client.step();
            }
        }

        /// Ends the requests and waits for the one response there must be.
        pub fn only(c: *Self, arena: Allocator) Error!M.Response {
            try c.endSend();
            const response = try c.receive(arena) orelse return c.wrong("the server sent no response");
            if (try c.receive(arena) != null) return c.wrong("the server sent more than one response");
            return response;
        }

        fn wrong(c: *Self, message: []const u8) Error {
            c.raw.status = null;
            try c.client.channel.fail(c.raw, .internal, message);
            return error.CallFailed;
        }

        /// Waits for the metadata that comes before the first response.
        pub fn header(c: *Self) Error![]const Entry {
            while (!c.raw.header_received and c.raw.status == null) try c.client.step();
            return c.raw.header;
        }

        /// After the last response.
        pub fn trailer(c: *const Self) []const Entry {
            return c.raw.trailer;
        }

        /// Null while the call goes on.
        pub fn status(c: *const Self) ?Status {
            return c.raw.status;
        }

        /// The server hears of it with the next octets that are sent.
        pub fn cancel(c: *Self) Error!void {
            try c.client.channel.fail(c.raw, .cancelled, "cancelled");
            c.raw.tidy();
            _ = try c.client.flush();
        }

        /// Frees the call, and cancels it if it is not over.
        pub fn close(c: *Self) void {
            const ch = &c.client.channel;
            ch.close(c.raw) catch {
                // No memory to tell the server.
                ch.lost = true;
            };
            _ = c.client.flush() catch {
                ch.lost = true;
            };
        }
    };
}
