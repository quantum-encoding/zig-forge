//! websocket-fuzz SECONDS [SEED]: frames in any order and damaged, to `Connection`, against a
//! second reading of RFC 6455 written here. Both must take and refuse the same, at the same byte.

const std = @import("std");
const ws = @import("websocket");

const limit = 300;

/// The rules as a table of what may come, without the library's types.
const Model = struct {
    server: bool,
    open_message: ?bool = null, // text
    closed: bool = false,
    message: std.ArrayList(u8) = .empty,

    const Step = union(enum) { more, refused, bytes: struct { usize, ?[]const u8, ?[]const u8 } };

    fn step(m: *Model, gpa: std.mem.Allocator, in: []const u8, scratch: []u8) !Step {
        if (in.len < 2) return .more;
        const kind = in[0] & 15;
        const last = in[0] >> 7 == 1;
        const short = in[1] & 127;
        const wide: usize = if (short == 126) 2 else if (short == 127) 8 else 0;
        const at = 2 + wide + if (in[1] >> 7 == 1) @as(usize, 4) else 0;
        // A header is refused at the first byte that shows it.
        if (in[0] & 0x70 != 0 or (kind > 2 and kind < 8) or kind > 10) return .refused;
        if (in.len < 2 + wide) return .more;
        var n: u64 = if (wide == 0) short else 0;
        for (in[2..][0..wide]) |c| n = n << 8 | c;
        if ((wide == 2 and n <= 125) or (wide == 8 and n <= 0xffff) or n >= 1 << 63) return .refused;
        if (kind >= 8 and (!last or n > 125)) return .refused;
        if (in.len < at) return .more;
        if ((in[1] >> 7 == 1) != m.server or m.closed) return .refused;
        if (kind < 8) {
            if ((kind == 0) != (m.open_message != null)) return .refused;
            if (n + m.message.items.len > limit) return .refused;
        }
        if (n > ws.websocket.max_frame_size) return .refused;
        if (in.len < at + n) return .more;
        const data = scratch[0..@intCast(n)];
        for (data, in[at..][0..data.len], 0..) |*to, c, i| to.* = c ^ if (m.server) in[at - 4 + (i & 3)] else 0;
        const used = at + data.len;
        switch (kind) {
            8 => {
                m.closed = true;
                if (n == 1) return .refused;
                if (n > 1) {
                    const code = @as(u16, data[0]) * 256 + data[1];
                    const known = [_]u16{ 1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014 };
                    if (std.mem.indexOfScalar(u16, &known, code) == null and (code < 3000 or code > 4999)) return .refused;
                    if (!utf8(data[2..])) return .refused;
                }
                return .{ .bytes = .{ used, null, null } };
            },
            9 => return .{ .bytes = .{ used, null, data } },
            10 => return .{ .bytes = .{ used, null, null } },
            else => {
                if (kind != 0) m.open_message = kind == 1;
                try m.message.appendSlice(gpa, data);
                if (!last) return .{ .bytes = .{ used, null, null } };
                if (m.open_message.? and !utf8(m.message.items)) return .refused;
                m.open_message = null;
                return .{ .bytes = .{ used, m.message.items, null } };
            },
        }
    }
};

/// Table 3-7 of the Unicode standard.
fn utf8(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const lo: u8, const hi: u8, const more: usize = switch (c) {
            0...0x7f => .{ 0, 0, 0 },
            0xc2...0xdf => .{ 0x80, 0xbf, 1 },
            0xe0 => .{ 0xa0, 0xbf, 2 },
            0xed => .{ 0x80, 0x9f, 2 },
            0xe1...0xec, 0xee, 0xef => .{ 0x80, 0xbf, 2 },
            0xf0 => .{ 0x90, 0xbf, 3 },
            0xf1...0xf3 => .{ 0x80, 0xbf, 3 },
            0xf4 => .{ 0x80, 0x8f, 3 },
            else => return false,
        };
        if (s.len - i <= more) return false;
        if (more > 0 and (s[i + 1] < lo or s[i + 1] > hi)) return false;
        for (s[i + 1 ..][0..more]) |t| if (t & 0xc0 != 0x80) return false;
        i += 1 + more;
    }
    return true;
}

fn frame(r: std.Random, out: *std.ArrayList(u8), gpa: std.mem.Allocator, masked: bool, inside: *bool) !void {
    const odd = r.uintLessThan(u8, 40) == 0;
    const control = r.uintLessThan(u8, 4) == 0;
    const kind: u8 = if (odd) r.int(u4) else if (control) ([_]u8{ 9, 9, 9, 10, 10, 10, 8 })[r.uintLessThan(usize, 7)] else if (inside.*) 0 else 1 + r.uintLessThan(u8, 2);
    const last = control or r.boolean();
    if (kind < 8) inside.* = !last;
    var payload: [400]u8 = undefined;
    var n: usize = r.uintLessThan(usize, if (r.uintLessThan(u8, 6) == 0) 400 else 30);
    if (control and r.uintLessThan(u8, 20) != 0) n = @min(n, 125);
    for (payload[0..n], 0..) |*c, i| c.* = "a\xc3\xa9\xe2\x82\xac"[i % 6];
    if (r.uintLessThan(u8, 10) == 0) for (payload[0..n]) |*c| {
        if (r.uintLessThan(u8, 10) == 0) c.* = r.int(u8);
    };
    if (kind == 8 and n > 1) std.mem.writeInt(u16, payload[0..2], if (r.boolean()) r.uintLessThan(u16, 5100) else 1000 + r.uintLessThan(u16, 18), .big);
    try out.append(gpa, kind | (if (last) @as(u8, 128) else 0) | if (r.uintLessThan(u8, 200) == 0) @as(u8, r.int(u3)) << 4 else 0);
    const m: u8 = if (masked != (r.uintLessThan(u8, 200) == 0)) 128 else 0;
    const wide = r.uintLessThan(u8, 100);
    if (wide == 0) {
        try out.append(gpa, m | 127);
        try out.appendNTimes(gpa, if (r.boolean()) 0 else r.int(u8), 6);
        try out.appendSlice(gpa, &.{ @intCast(n >> 8), @truncate(n) });
    } else if (wide == 1 or n > 125) {
        try out.appendSlice(gpa, &.{ m | 126, @intCast(n >> 8), @truncate(n) });
    } else try out.append(gpa, m | @as(u8, @intCast(n)));
    var key: [4]u8 = @splat(0);
    if (m != 0) {
        r.bytes(&key);
        try out.appendSlice(gpa, &key);
    }
    for (payload[0..n], 0..) |c, i| try out.append(gpa, c ^ key[i % 4]);
}

fn once(gpa: std.mem.Allocator, seed: u64) !bool {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const server = r.boolean();
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    var inside = false;
    for (0..r.uintLessThan(usize, 12) + 1) |_| try frame(r, &wire, gpa, server, &inside);
    if (r.uintLessThan(u8, 4) == 0) wire.items[r.uintLessThan(usize, wire.items.len)] ^= @as(u8, 1) << r.int(u3);
    if (r.uintLessThan(u8, 6) == 0) wire.shrinkRetainingCapacity(r.uintLessThan(usize, wire.items.len));

    var conn: ws.Connection = .init(gpa, server);
    defer conn.deinit();
    conn.max_message_size = limit;
    var model: Model = .{ .server = server };
    defer model.message.deinit(gpa);
    var scratch: [70_000]u8 = undefined;
    var rest: []const u8 = wire.items;
    var messages: usize = 0;
    while (true) {
        const want = try model.step(gpa, rest, &scratch);
        const got = library(gpa, &conn, rest);
        if (got) |used| {
            if (want != .bytes or want.bytes[0] != used) return error.Accepted;
            const m = try conn.getMessage();
            defer if (m) |x| gpa.free(x.payload);
            if ((m == null) != (want.bytes[1] == null)) return error.Message;
            if (m) |x| {
                if (!std.mem.eql(u8, x.payload, want.bytes[1].?)) return error.Message;
                model.message.clearRetainingCapacity();
                messages += 1;
            }
            const pong = conn.getPendingPong();
            defer if (pong) |x| gpa.free(x);
            if ((pong == null) != (want.bytes[2] == null)) return error.Pong;
            if (pong) |x| if (!std.mem.eql(u8, x, want.bytes[2].?)) return error.Pong;
            rest = rest[used..];
        } else |err| switch (err) {
            error.IncompleteHeader, error.IncompleteFrame => return if (want == .more) messages > 1 else error.Waits,
            error.OutOfMemory => return err,
            else => return if (want == .refused) messages > 1 else error.Refused,
        }
    }
}

fn library(gpa: std.mem.Allocator, conn: *ws.Connection, in: []const u8) !usize {
    try conn.checkHeader((try ws.FrameHeader.fromBytes(in)).header);
    const r = try ws.Frame.fromBytes(gpa, in);
    defer gpa.free(r.frame.payload);
    try conn.processFrame(&r.frame);
    return r.bytes_consumed;
}

var next: std.atomic.Value(u64) = .init(0);
var deep: std.atomic.Value(u64) = .init(0);

fn now() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

fn work(until: i64) void {
    while (now() < until) for (0..200) |_| {
        const seed = next.fetchAdd(1, .monotonic);
        const d = once(std.heap.smp_allocator, seed) catch |e| {
            std.debug.print("FOUND seed {d}: {t}\n", .{ seed, e });
            std.process.exit(1);
        };
        if (d) _ = deep.fetchAdd(1, .monotonic);
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) next.raw = try std.fmt.parseInt(u64, args[2], 10);
    const until = now() + try std.fmt.parseInt(i64, args[1], 10);
    var threads: [64]std.Thread = undefined;
    const n = @min(threads.len, try std.Thread.getCpuCount());
    for (threads[0..n]) |*t| t.* = try .spawn(.{}, work, .{until});
    for (threads[0..n]) |t| t.join();
    std.debug.print("{d} connections, {d} with several messages, no difference\n", .{ next.raw, deep.raw });
}
