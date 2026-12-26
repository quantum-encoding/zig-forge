//! gRPC over one HTTP/2 connection, either side, without I/O: calls, messages in their
//! frames, metadata, status, deadlines, and limits on what a peer can make us hold.

const std = @import("std");
const http2 = @import("http2");
const protobuf = @import("protobuf");
const metadata = @import("metadata.zig");
const status_mod = @import("status.zig");

const Allocator = std.mem.Allocator;
const Field = http2.Field;
const Code = status_mod.Code;
const Status = status_mod.Status;
const Entry = metadata.Entry;

const prefix_len = 5;
/// What a buffer keeps when it is empty.
const spare_len = 64 << 10;

pub const Options = struct {
    http2: http2.Config = .{ .stream_window = 1 << 18, .connection_window = 1 << 24 },
    /// The largest message taken. A larger one ends its call with RESOURCE_EXHAUSTED, before
    /// memory is taken for it.
    max_message: u32 = 4 << 20,
    /// Octets received and not yet taken, of all calls together.
    max_received: usize = 32 << 20,
    /// Octets of messages waiting to be sent on one call, beyond which it is not `ready`.
    max_queued: usize = 1 << 20,
};

pub const SendError = error{
    OutOfMemory,
    /// The call is over: `status` says how.
    CallOver,
    /// The message is not valid (a required field, UTF-8, nesting), or over 4 GiB.
    InvalidMessage,
    InvalidMetadata,
};

pub const OpenError = error{
    OutOfMemory,
    InvalidMetadata,
    /// As many calls are open as the peer allows.
    TooManyCalls,
    /// The connection takes no more calls: make a new one.
    ConnectionOver,
};

pub const Call = struct {
    channel: *Channel,
    id: u31,
    /// Lives as long as the call.
    arena_state: std.heap.ArenaAllocator,
    /// "/package.Service/Method"
    path: []const u8 = "",
    authority: []const u8 = "",
    /// What the peer sent before its messages.
    header: []const Entry = &.{},
    /// Client: what the server sent after them.
    trailer: []const Entry = &.{},
    /// By the clock of the connection.
    deadline_ms: ?u64 = null,
    /// Set when the call is over.
    status: ?Status = null,
    /// Free for the driver.
    user: ?*anyopaque = null,

    in: std.ArrayList(u8) = .empty,
    /// Of `in`: taken already.
    in_start: usize = 0,
    /// Octets the peer may not yet send again.
    unreleased: usize = 0,
    /// The peer sends no more.
    in_ended: bool = false,
    header_received: bool = false,

    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    header_sent: bool = false,
    out_ended: bool = false,
    /// Our end of the stream has been told to HTTP/2.
    out_closed: bool = false,
    /// Server: fields that go out after the last message.
    last_fields: []const Field = &.{},
    /// Server: metadata for the header, until it is sent.
    pending_header: []const Field = &.{},

    pub fn arena(c: *Call) Allocator {
        return c.arena_state.allocator();
    }

    /// Whether more should be sent now. `send` takes messages also when not, and holds them.
    pub fn ready(c: *const Call) bool {
        return c.status == null and !c.out_ended and c.queued() < c.channel.options.max_queued;
    }

    pub fn queued(c: *const Call) usize {
        return c.out.items.len - c.out_start;
    }

    /// Queues one message, a generated struct.
    pub fn send(c: *Call, msg: anytype) SendError!void {
        if (c.status != null or c.out_ended) return error.CallOver;
        const n = protobuf.encodedLen(msg) catch return error.InvalidMessage;
        if (n > std.math.maxInt(u32)) return error.InvalidMessage;
        const gpa = c.channel.gpa;
        if (c.out_start > 0 and c.out_start >= c.out.items.len - c.out_start) {
            std.mem.copyForwards(u8, c.out.items, c.out.items[c.out_start..]);
            c.out.items.len -= c.out_start;
            c.out_start = 0;
        }
        const buf = try c.out.addManyAsSlice(gpa, prefix_len + n);
        buf[0] = 0; // not compressed
        std.mem.writeInt(u32, buf[1..5], @intCast(n), .big);
        _ = protobuf.encode(msg, buf[prefix_len..]) catch {
            c.out.items.len -= buf.len;
            return error.InvalidMessage;
        };
    }

    /// The next message, or null: `in_ended` or `status` tells whether more can come. It is
    /// valid until the next call of anything here.
    pub fn take(c: *Call) Allocator.Error!?[]const u8 {
        const rest = c.in.items[c.in_start..];
        const n = messageLen(rest) orelse prefix_len;
        if (rest.len < n) {
            c.tidy();
            return null;
        }
        c.in_start += n;
        c.channel.received -= n;
        // If the next one is bad that shows in `status`; this one is good, and stays in place.
        try c.settle();
        return rest[prefix_len..n];
    }

    /// Gives back memory that messages have left, taken, sent or forgotten: `received` and
    /// `queued` count what is there. What `take` gave out is no longer valid.
    pub fn tidy(c: *Call) void {
        const gpa = c.channel.gpa;
        const rest = c.in.items[c.in_start..];
        if (c.in.capacity > spare_len and rest.len < c.in.capacity / 2) {
            std.mem.copyForwards(u8, c.in.items[0..rest.len], rest);
            c.in_start = 0;
            c.in.shrinkAndFree(gpa, rest.len);
        }
        if (c.out.capacity > spare_len and c.queued() == 0) {
            c.out.clearAndFree(gpa);
            c.out_start = 0;
        }
    }

    /// Forgets the messages not taken.
    fn discard(c: *Call) Allocator.Error!void {
        const ch = c.channel;
        ch.received -= c.in.items.len - c.in_start;
        c.in_start = c.in.items.len;
        try ch.http.release(c.id, c.unreleased);
        c.unreleased = 0;
    }

    /// Of the message at the start of `rest`, with its prefix, once that is there.
    fn messageLen(rest: []const u8) ?usize {
        if (rest.len < prefix_len) return null;
        return prefix_len + @as(usize, std.mem.readInt(u32, rest[1..5], .big));
    }

    /// After the messages at hand changed: refuse a bad one, make room for one that is not all
    /// here. Whole messages that wait are not released, which stops a peer that is too fast.
    fn settle(c: *Call) Allocator.Error!void {
        const ch = c.channel;
        const rest = c.in.items[c.in_start..];
        if (rest.len >= prefix_len) {
            if (rest[0] != 0) return c.spoil(.internal, if (rest[0] == 1) "compressed message without grpc-encoding" else "invalid message prefix");
            if (std.mem.readInt(u32, rest[1..5], .big) > ch.options.max_message) return c.spoil(.resource_exhausted, "message too large");
        }
        if (messageLen(rest)) |n| if (rest.len >= n) return;
        if (c.in_ended and rest.len > 0) return c.spoil(.internal, "the last message is cut off");
        try ch.http.release(c.id, c.unreleased);
        c.unreleased = 0;
    }

    /// A bad message counts for more than the status that came after it.
    fn spoil(c: *Call, code: Code, message: []const u8) Allocator.Error!void {
        c.status = null;
        return c.channel.fail(c, code, message);
    }

    fn append(c: *Call, bytes: []const u8) Allocator.Error!void {
        if (c.in_start > 0 and c.in_start >= c.in.items.len - c.in_start) {
            const left = c.in.items.len - c.in_start;
            std.mem.copyForwards(u8, c.in.items[0..left], c.in.items[c.in_start..]);
            c.in.items.len = left;
            c.in_start = 0;
        }
        try c.in.appendSlice(c.channel.gpa, bytes);
        c.channel.received += bytes.len;
    }

    /// Server: metadata to go before the first message.
    pub fn setHeader(c: *Call, entries: []const Entry) SendError!void {
        if (c.header_sent) return error.CallOver;
        var list: std.ArrayList(Field) = .empty;
        try list.appendSlice(c.arena(), c.pending_header);
        try metadata.encode(c.arena(), &list, try copy(c.arena(), entries));
        c.pending_header = list.items;
    }

    /// Server: send the header now, and not with the first message.
    pub fn flushHeader(c: *Call) Allocator.Error!void {
        if (c.status == null) try c.channel.sendHeader(c);
    }

    /// Client: no more messages from us.
    pub fn endSend(c: *Call) void {
        c.out_ended = true;
    }

    /// Server: the end of the call. Messages queued before go out first.
    pub fn finish(c: *Call, status: Status, trailer: []const Entry) SendError!void {
        if (c.status != null) return error.CallOver;
        const a = c.arena();
        var list: std.ArrayList(Field) = .empty;
        try list.append(a, .{ .name = "grpc-status", .value = try std.fmt.allocPrint(a, "{d}", .{@intFromEnum(status.code)}) });
        if (status.message.len > 0) {
            // What the peer would refuse as too long a header would hide the status.
            var n = @min(status.message.len, 1024);
            while (n > 0 and n < status.message.len and status.message[n] & 0xc0 == 0x80) n -= 1;
            const m = status.message[0..n];
            try list.append(a, .{ .name = "grpc-message", .value = try status_mod.encodeMessage(a, m) });
        }
        try metadata.encode(a, &list, try copy(a, trailer));
        c.last_fields = list.items;
        c.out_ended = true;
        c.status = .{ .code = status.code, .message = try a.dupe(u8, status.message) };
        try c.discard();
    }
};

fn copy(arena: Allocator, entries: []const Entry) Allocator.Error![]const Entry {
    const out = try arena.dupe(Entry, entries);
    for (out) |*e| e.* = .{ .name = try arena.dupe(u8, e.name), .value = try arena.dupe(u8, e.value) };
    return out;
}

pub const Channel = struct {
    gpa: Allocator,
    http: http2.Connection,
    options: Options,
    calls: std.ArrayList(*Call) = .empty,
    /// Of all calls: octets in `in`, not taken.
    received: usize = 0,
    /// Server: calls that `accept` has not given out.
    fresh: usize = 0,
    /// No more calls can begin, and those open got no answer.
    lost: bool = false,
    /// How the peer broke HTTP/2.
    failure: ?@FieldType(http2.Event, "failed") = null,

    /// Must stay where it is while there are calls.
    pub fn init(gpa: Allocator, side: http2.connection.Role, options: Options, clock: http2.Clock) Allocator.Error!Channel {
        return .{ .gpa = gpa, .http = try .init(gpa, side, options.http2, clock), .options = options };
    }

    pub fn deinit(ch: *Channel) void {
        while (ch.calls.items.len > 0) ch.free(ch.calls.items[ch.calls.items.len - 1]);
        ch.calls.deinit(ch.gpa);
        ch.http.deinit();
        ch.* = undefined;
    }

    fn role(ch: *const Channel) http2.connection.Role {
        return ch.http.role;
    }

    pub fn now(ch: *const Channel) u64 {
        return ch.http.clock.nowMs();
    }

    fn create(ch: *Channel, id: u31) Allocator.Error!*Call {
        try ch.calls.ensureUnusedCapacity(ch.gpa, 1);
        const c = try ch.gpa.create(Call);
        c.* = .{ .channel = ch, .id = id, .arena_state = .init(ch.gpa) };
        ch.calls.appendAssumeCapacity(c); // zig-lens-ignore: ASSUME-CAPACITY reserved above
        return c;
    }

    /// Forgets a call. One that is not over is cancelled.
    pub fn close(ch: *Channel, c: *Call) Allocator.Error!void {
        if (!c.in_ended or !c.out_closed) try ch.http.reset(c.id, .cancel);
        try ch.http.release(c.id, c.unreleased);
        ch.free(c);
    }

    fn free(ch: *Channel, c: *Call) void {
        ch.received -= c.in.items.len - c.in_start;
        for (ch.calls.items, 0..) |x, i| if (x == c) {
            _ = ch.calls.orderedRemove(i);
            break;
        };
        c.in.deinit(ch.gpa);
        c.out.deinit(ch.gpa);
        c.arena_state.deinit();
        ch.gpa.destroy(c);
    }

    fn find(ch: *Channel, id: u31) ?*Call {
        for (ch.calls.items) |c| if (c.id == id) return c;
        return null;
    }

    /// Client: begin a call. `timeout_ms` counts from now.
    pub fn open(ch: *Channel, target: Target, path: []const u8, entries: []const Entry, timeout_ms: ?u64) OpenError!*Call {
        if (ch.lost) return error.ConnectionOver;
        const c = try ch.create(0);
        errdefer ch.free(c);
        const a = c.arena();
        var list: std.ArrayList(Field) = .empty;
        try list.appendSlice(a, &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = target.scheme },
            .{ .name = ":path", .value = path },
            .{ .name = ":authority", .value = target.authority },
            .{ .name = "te", .value = "trailers" },
            .{ .name = "content-type", .value = "application/grpc" },
        });
        if (target.user_agent.len > 0) try list.append(a, .{ .name = "user-agent", .value = target.user_agent });
        if (timeout_ms) |ms| {
            const buf = try a.create([9]u8);
            try list.append(a, .{ .name = "grpc-timeout", .value = metadata.formatTimeout(buf, ms) });
            c.deadline_ms = ch.now() +| ms;
        }
        try metadata.encode(a, &list, entries);
        c.id = ch.http.open(list.items, false) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooManyStreams => error.TooManyCalls,
            error.GoingAway, error.ConnectionClosed => error.ConnectionOver,
            else => error.InvalidMetadata,
        };
        c.path = try a.dupe(u8, path);
        c.header_sent = true;
        return c;
    }

    /// Server: a call that began since the last time.
    pub fn accept(ch: *Channel) ?*Call {
        if (ch.fresh == 0) return null;
        const c = ch.calls.items[ch.calls.items.len - ch.fresh];
        ch.fresh -= 1;
        return c;
    }

    /// Ends the call from our side: the server tells the client, the client cancels.
    pub fn fail(ch: *Channel, c: *Call, code: Code, message: []const u8) Allocator.Error!void {
        if (c.status != null) return;
        c.out_start = c.out.items.len;
        if (ch.role() == .server) {
            c.finish(.{ .code = code, .message = message }, &.{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable, // no metadata, and not over
            };
        } else {
            c.status = .{ .code = code, .message = try c.arena().dupe(u8, message) };
            try c.discard();
            try ch.http.reset(c.id, .cancel);
            c.out_closed = true;
        }
    }

    /// The earliest deadline of a call that still has something to do.
    pub fn nextDeadline(ch: *const Channel) ?u64 {
        var first: ?u64 = null;
        for (ch.calls.items) |c| if (c.status == null or !c.out_closed) if (c.deadline_ms) |d| {
            first = @min(first orelse d, d);
        };
        return first;
    }

    /// Ends the calls whose deadline has passed.
    pub fn expire(ch: *Channel) Allocator.Error!void {
        const t = ch.now();
        for (ch.calls.items) |c| if (c.deadline_ms) |d| if (d <= t) {
            if (c.status == null) {
                try ch.fail(c, .deadline_exceeded, "deadline exceeded");
            } else if (!c.out_closed) { // the client does not read what is left
                try ch.http.reset(c.id, .cancel);
                c.out_closed = true;
            }
        };
    }

    /// The stream of octets ended or broke: no call gets an answer any more.
    pub fn lose(ch: *Channel) Allocator.Error!void {
        ch.lost = true;
        for (ch.calls.items) |c| try ch.drop(c, .unavailable, "connection lost");
    }

    /// The peer ended the call.
    fn drop(ch: *Channel, c: *Call, code: Code, message: []const u8) Allocator.Error!void {
        _ = ch;
        c.out_closed = true;
        if (c.status != null) return;
        c.status = .{ .code = code, .message = try c.arena().dupe(u8, message) };
        try c.discard();
    }

    /// Octets to send. Valid until the next call of anything here.
    pub fn pendingOutput(ch: *Channel) Allocator.Error![]const u8 {
        for (ch.calls.items) |c| try ch.push(c);
        return ch.http.pendingOutput();
    }

    pub fn outputSent(ch: *Channel, n: usize) void {
        ch.http.outputSent(n);
    }

    fn sendHeader(ch: *Channel, c: *Call) Allocator.Error!void {
        if (c.header_sent) return;
        c.header_sent = true;
        var list: std.ArrayList(Field) = .empty;
        try list.appendSlice(c.arena(), &.{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "application/grpc" } });
        try list.appendSlice(c.arena(), c.pending_header);
        try ch.head(c, ch.http.respond(c.id, list.items, false));
    }

    /// What became of a header or trailer of ours.
    fn head(ch: *Channel, c: *Call, result: http2.connection.SendError!void) Allocator.Error!void {
        result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ConnectionClosed, error.StreamClosed => c.out_closed = true,
            // More metadata than the peer takes.
            else => {
                try ch.http.reset(c.id, .internal_error);
                c.out_closed = true;
            },
        };
    }

    /// Hands to HTTP/2 what it takes of a call's output.
    fn push(ch: *Channel, c: *Call) Allocator.Error!void {
        if (c.out_closed) return;
        const server = ch.role() == .server;
        if (c.queued() > 0) {
            if (server) try ch.sendHeader(c);
            if (c.out_closed) return;
            const n = ch.http.sendData(c.id, c.out.items[c.out_start..], c.out_ended and !server) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    c.out_closed = true;
                    return;
                },
            };
            c.out_start += n;
            if (c.queued() > 0) return;
            c.out_start = 0;
            c.out.clearRetainingCapacity();
            c.tidy();
            if (c.out_ended and !server) {
                c.out_closed = true;
                return;
            }
        }
        if (!c.out_ended) return;
        if (server) {
            if (c.header_sent) {
                try ch.head(c, ch.http.sendTrailers(c.id, c.last_fields));
            } else { // all in one header
                var list: std.ArrayList(Field) = .empty;
                try list.appendSlice(c.arena(), &.{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "application/grpc" } });
                try list.appendSlice(c.arena(), c.pending_header);
                try list.appendSlice(c.arena(), c.last_fields);
                c.header_sent = true;
                try ch.head(c, ch.http.respond(c.id, list.items, true));
            }
            // RFC 9113 §8.1: the client need not send the rest.
            if (!c.in_ended) try ch.http.reset(c.id, .no_error);
        } else {
            _ = ch.http.sendData(c.id, "", true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
        c.out_closed = true;
    }

    /// Takes octets from the peer.
    pub fn receive(ch: *Channel, bytes: []const u8) Allocator.Error!void {
        if (ch.lost) return;
        var rest = bytes;
        while (rest.len > 0) {
            const got = try ch.http.receive(rest);
            rest = rest[got.consumed..];
            if (got.event) |e| try ch.on(e) else if (got.consumed == 0) break;
        }
        for (ch.calls.items) |c| c.tidy();
    }

    fn on(ch: *Channel, event: http2.Event) Allocator.Error!void {
        switch (event) {
            .request => |r| try ch.begin(r.stream, r.head, r.fields, r.end_stream),
            .request_too_large => |r| {
                const list = [_]Field{.{ .name = ":status", .value = "431" }};
                ch.http.respond(r.stream, &list, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                if (!r.end_stream) try ch.http.reset(r.stream, .no_error);
            },
            .data => |d| {
                const c = ch.find(d.stream) orelse return ch.http.release(d.stream, d.bytes.len);
                c.unreleased += d.bytes.len;
                if (d.end_stream) c.in_ended = true;
                if (c.status != null) {
                    try ch.http.release(c.id, c.unreleased);
                    c.unreleased = 0;
                    return;
                }
                if (ch.role() == .client and !c.header_received) return ch.fail(c, .unknown, "content that is not gRPC");
                if (ch.received + d.bytes.len > ch.options.max_received) return ch.fail(c, .resource_exhausted, "too much is waiting to be read");
                try c.append(d.bytes);
                try c.settle();
                if (d.end_stream and ch.role() == .client) try ch.fail(c, .unknown, "the server sent no status");
            },
            .trailers => |t| {
                const c = ch.find(t.stream) orelse return;
                c.in_ended = true;
                if (ch.role() == .server) {
                    if (c.status == null) try c.settle();
                } else try ch.end(c, t.fields);
            },
            .response => |r| {
                const c = ch.find(r.stream) orelse return;
                if (r.end_stream) c.in_ended = true;
                if (c.status != null) return;
                if (r.head.status != 200 or !metadata.isGrpc(metadata.field(r.fields, "content-type") orelse "")) {
                    // A status of gRPC's own says more than that of a proxy.
                    if (r.end_stream and metadata.field(r.fields, "grpc-status") != null) return ch.end(c, r.fields);
                    const text = try std.fmt.allocPrint(c.arena(), "the answer is not gRPC: HTTP status {d}", .{r.head.status});
                    return ch.fail(c, .fromHttp(r.head.status), text);
                }
                if (r.end_stream) return ch.end(c, r.fields);
                c.header_received = true;
                if (metadata.field(r.fields, "grpc-encoding")) |e| if (!std.mem.eql(u8, e, "identity")) return ch.fail(c, .internal, "the server compresses");
                c.header = metadata.decode(c.arena(), r.fields) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidMetadata => return ch.fail(c, .internal, "metadata is not base64"),
                };
            },
            .reset => |r| {
                const c = ch.find(r.stream) orelse return;
                c.in_ended = true;
                try ch.drop(c, .fromReset(r.code), "the stream was reset");
            },
            .goaway => |g| for (ch.calls.items) |c| {
                if (ch.role() == .client and c.id > g.last_stream) try ch.drop(c, .unavailable, "the server is going away");
            },
            .failed => |f| {
                ch.failure = f;
                try ch.lose();
            },
            .informational, .window, .settings, .pong => {},
        }
    }

    /// Client: the fields with the status.
    fn end(ch: *Channel, c: *Call, fields: []const Field) Allocator.Error!void {
        if (c.status != null) return;
        c.trailer = metadata.decode(c.arena(), fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMetadata => return ch.fail(c, .internal, "metadata is not base64"),
        };
        const code: Code = if (metadata.field(fields, "grpc-status")) |s| .parse(s) else .unknown;
        const message = if (metadata.field(fields, "grpc-message")) |m| try status_mod.decodeMessage(c.arena(), m) else "";
        c.in_ended = true;
        // A message cut off is found here, or when those before it have been taken.
        try c.settle();
        if (c.status != null) return;
        c.status = .{ .code = code, .message = message };
        if (!c.out_closed) {
            try ch.http.reset(c.id, .cancel);
            c.out_closed = true;
        }
    }

    /// Server: a request.
    fn begin(ch: *Channel, id: u31, request: @FieldType(@FieldType(http2.Event, "request"), "head"), fields: []const Field, ended: bool) Allocator.Error!void {
        const refusal: ?[]const u8 = if (!std.mem.eql(u8, request.method, "POST"))
            "405"
        else if (!metadata.isGrpc(metadata.field(fields, "content-type") orelse ""))
            "415"
        else
            null;
        if (refusal) |http_status| {
            const list = [_]Field{.{ .name = ":status", .value = http_status }};
            ch.http.respond(id, &list, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            if (!ended) try ch.http.reset(id, .no_error);
            return;
        }
        const c = try ch.create(id);
        ch.fresh += 1;
        c.header_received = true;
        c.in_ended = ended;
        const a = c.arena();
        c.path = try a.dupe(u8, request.path);
        c.authority = try a.dupe(u8, request.authority);
        if (metadata.field(fields, "grpc-timeout")) |t| {
            const ms = metadata.parseTimeout(t) orelse return ch.fail(c, .internal, "malformed grpc-timeout");
            c.deadline_ms = ch.now() +| ms;
        }
        if (metadata.field(fields, "grpc-encoding")) |e| if (!std.mem.eql(u8, e, "identity")) {
            c.pending_header = &.{.{ .name = "grpc-accept-encoding", .value = "identity" }};
            return ch.fail(c, .unimplemented, "compression is not supported");
        };
        c.header = metadata.decode(a, fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMetadata => return ch.fail(c, .internal, "metadata is not base64"),
        };
    }
};

pub const Target = struct {
    /// Host, or host:port.
    authority: []const u8,
    scheme: []const u8 = "http",
    user_agent: []const u8 = "grpc-zig",
};
