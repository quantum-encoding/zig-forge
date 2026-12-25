//! Test support: a connection whose peer's frames are written octet by octet, so that it can
//! break every rule.

const std = @import("std");
const http2 = @import("http2");
const frame = http2.frame;
const hpack = http2.hpack;
const testing = std.testing;
const gpa = testing.allocator;
const Connection = http2.Connection;
const Config = http2.Config;
const Event = http2.Event;
const ErrorCode = http2.ErrorCode;
const flag = frame.flag;

pub var fake_ms: u64 = 0;

fn fakeNow(_: ?*anyopaque) u64 {
    return fake_ms;
}
pub const clock: http2.Clock = .{ .nowFn = fakeNow };

/// One frame the connection sent, copied.
pub const Sent = struct { h: frame.Header, payload: []const u8 };

pub const Rig = struct {
    c: Connection,
    in: std.ArrayList(u8) = .empty,
    arena: std.heap.ArenaAllocator,
    enc: hpack.Encoder,

    /// Preface and SETTINGS exchanged and acknowledged, and their output read.
    pub fn init(role: http2.connection.Role, config: Config) !Rig {
        var r = try raw(role, config);
        errdefer r.deinit();
        if (role == .server) try r.in.appendSlice(gpa, frame.client_preface);
        try r.put(.settings, 0, 0, "");
        try r.put(.settings, flag.ack, 0, "");
        try testing.expect((try r.next()).? == .settings);
        try testing.expectEqual(null, try r.next());
        _ = try r.sent();
        return r;
    }

    pub fn raw(role: http2.connection.Role, config: Config) !Rig {
        fake_ms = 0;
        var c = try Connection.init(gpa, role, config, clock);
        errdefer c.deinit();
        return .{ .c = c, .arena = .init(gpa), .enc = try hpack.Encoder.init(gpa, 4096) };
    }

    pub fn deinit(r: *Rig) void {
        r.c.deinit();
        r.in.deinit(gpa);
        r.arena.deinit();
        r.enc.deinit(gpa);
    }

    pub fn put(r: *Rig, kind: frame.Type, flags: u8, stream: u31, payload: []const u8) !void {
        try r.in.appendSlice(gpa, &(frame.Header{ .length = @intCast(payload.len), .type = kind, .flags = flags, .stream = stream }).write());
        try r.in.appendSlice(gpa, payload);
    }

    pub fn word(r: *Rig, kind: frame.Type, stream: u31, value: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, value, .big);
        try r.put(kind, 0, stream, &b);
    }

    pub fn setting(r: *Rig, id: frame.Setting, value: u32) !void {
        var b: [6]u8 = undefined;
        std.mem.writeInt(u16, b[0..2], @backingInt(id), .big);
        std.mem.writeInt(u32, b[2..6], value, .big);
        try r.put(.settings, 0, 0, &b);
    }

    pub fn block(r: *Rig, list: []const http2.Field) ![]const u8 {
        return r.enc.encode(list, try r.arena.allocator().alloc(u8, hpack.Encoder.maxEncodedLen(list)));
    }

    pub fn headers(r: *Rig, stream: u31, flags: u8, list: []const http2.Field) !void {
        try r.put(.headers, flag.end_headers | flags, stream, try r.block(list));
    }

    /// Event slices stay valid: a copy of the input is kept until the rig goes.
    pub fn next(r: *Rig) !?Event {
        const got = try r.c.receive(try r.arena.allocator().dupe(u8, r.in.items));
        const rest = r.in.items[got.consumed..];
        std.mem.copyForwards(u8, r.in.items, rest);
        r.in.shrinkRetainingCapacity(rest.len);
        return got.event;
    }

    pub fn drain(r: *Rig) !void {
        while (r.in.items.len > 0) _ = try r.next();
    }

    /// Everything the connection has queued, taken as sent.
    pub fn sent(r: *Rig) ![]const Sent {
        const a = r.arena.allocator();
        var bytes: []const u8 = try a.dupe(u8, r.c.pendingOutput());
        r.c.outputSent(bytes.len);
        if (std.mem.startsWith(u8, bytes, frame.client_preface)) bytes = bytes[frame.client_preface.len..];
        var out: std.ArrayList(Sent) = .empty;
        while (bytes.len > 0) {
            const h: frame.Header = .read(bytes[0..9]);
            try out.append(a, .{ .h = h, .payload = bytes[9..][0..h.length] });
            bytes = bytes[9 + @as(usize, h.length) ..];
        }
        return out.items;
    }

    pub fn expectFailed(r: *Rig, code: ErrorCode) !void {
        for (0..100_000) |_| {
            const e = try r.next() orelse {
                try testing.expect(r.in.items.len > 0);
                continue;
            };
            if (e != .failed) continue;
            try testing.expectEqual(code, e.failed.code);
            const frames = try r.sent();
            const last = frames[frames.len - 1];
            try testing.expectEqual(.goaway, last.h.type);
            try testing.expectEqual(@backingInt(code), std.mem.readInt(u32, last.payload[4..8], .big));
            try testing.expectError(error.ConnectionClosed, r.c.ping(@splat(0)));
            return;
        }
        return error.NeverFailed;
    }

    /// The next thing sent is RST_STREAM with this code.
    pub fn expectReset(r: *Rig, stream: u31, code: ErrorCode) !void {
        const frames = try r.sent();
        try testing.expect(frames.len >= 1);
        try testing.expectEqual(.rst_stream, frames[0].h.type);
        try testing.expectEqual(stream, frames[0].h.stream);
        try testing.expectEqual(@backingInt(code), std.mem.readInt(u32, frames[0].payload[0..4], .big));
    }
};

pub fn f(name: []const u8, value: []const u8) http2.Field {
    return .{ .name = name, .value = value };
}
pub const get = [_]http2.Field{ f(":method", "GET"), f(":scheme", "http"), f(":path", "/"), f(":authority", "x") };
pub const post = [_]http2.Field{ f(":method", "POST"), f(":scheme", "http"), f(":path", "/"), f(":authority", "x") };
pub const ok = [_]http2.Field{f(":status", "200")};
