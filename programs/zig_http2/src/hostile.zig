//! A connection fed mutated conversations, checked for its bounds after every step. Used by the
//! property tests and, for as long as wanted, by `zig build soak`.

const std = @import("std");
const http2 = @import("http2");
const frame = http2.frame;
const hpack = http2.hpack;
const Connection = http2.Connection;
const flag = frame.flag;
const es = flag.end_stream;

fn noTime(_: ?*anyopaque) u64 {
    return 0;
}
const still: http2.Clock = .{ .nowFn = noTime };

fn f(name: []const u8, value: []const u8) http2.Field {
    return .{ .name = name, .value = value };
}
const get = [_]http2.Field{ f(":method", "GET"), f(":scheme", "http"), f(":path", "/"), f(":authority", "x") };
const post = [_]http2.Field{ f(":method", "POST"), f(":scheme", "http"), f(":path", "/"), f(":authority", "x") };
const ok = [_]http2.Field{f(":status", "200")};

/// Writes frames into a fixed buffer.
const Peer = struct {
    out: std.Io.Writer,
    enc: hpack.Encoder,
    scratch: [512]u8 = undefined,

    fn preface(p: *Peer) !void {
        try p.out.writeAll(frame.client_preface);
    }
    fn put(p: *Peer, kind: frame.Type, flags: u8, stream: u31, payload: []const u8) !void {
        try p.out.writeAll(&(frame.Header{ .length = @intCast(payload.len), .type = kind, .flags = flags, .stream = stream }).write());
        try p.out.writeAll(payload);
    }
    fn word(p: *Peer, kind: frame.Type, stream: u31, value: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, value, .big);
        try p.put(kind, 0, stream, &b);
    }
    fn setting(p: *Peer, id: frame.Setting, value: u32) !void {
        var b: [6]u8 = undefined;
        std.mem.writeInt(u16, b[0..2], @backingInt(id), .big);
        std.mem.writeInt(u32, b[2..6], value, .big);
        try p.put(.settings, 0, 0, &b);
    }
    fn block(p: *Peer, list: []const http2.Field) ![]const u8 {
        return p.enc.encode(list, &p.scratch);
    }
    fn headers(p: *Peer, stream: u31, flags: u8, list: []const http2.Field) !void {
        try p.put(.headers, flag.end_headers | flags, stream, try p.block(list));
    }
};

pub fn hammer(gpa: std.mem.Allocator, role: http2.connection.Role, bytes: []const u8, cut: usize) !void {
    var c = try Connection.init(gpa, role, .{ .max_concurrent_streams = 4, .max_header_list_size = 1024, .max_header_block = 1024 }, still);
    defer c.deinit();
    if (role == .client) _ = try c.open(&get, true);
    var rest = bytes;
    while (rest.len > 0) {
        const got = try c.receive(rest[0..@min(rest.len, cut)]);
        if (got.consumed == 0) return error.NoProgress;
        rest = rest[got.consumed..];
        if (got.event) |e| switch (e) {
            .request => |q| c.respond(q.stream, &ok, q.stream % 4 == 1) catch {},
            .data => |d| {
                try c.release(d.stream, d.bytes.len);
                _ = c.sendData(d.stream, d.bytes, d.end_stream) catch 0;
            },
            else => {},
        };
        if (c.count > 4) return error.TooManyStreams;
        if (c.recv_window > c.config.connection_window) return error.WindowTooLarge;
        if (c.pendingOutput().len >= 1 << 20) return error.TooMuchOutput;
    }
}

/// A valid conversation to mutate.
fn conversation(r: *Peer, role: http2.connection.Role) !void {
    if (role == .server) try r.preface();
    try r.setting(.initial_window_size, 100);
    try r.put(.settings, flag.ack, 0, "");
    if (role == .server) {
        try r.headers(1, 0, &(post ++ .{f("content-length", "5")}));
        try r.put(.data, es, 1, "hello");
        try r.put(.headers, es, 3, try r.block(&get));
        try r.put(.continuation, flag.end_headers, 3, "");
        try r.headers(5, 0, &post);
        try r.headers(5, es, &.{f("a", "b")});
    } else {
        try r.headers(1, 0, &.{f(":status", "100")});
        try r.headers(1, 0, &ok);
        try r.put(.data, flag.padded, 1, "\x02hello??");
        try r.headers(1, es, &.{f("a", "b")});
    }
    try r.word(.window_update, 0, 5);
    try r.put(.ping, 0, 0, "12345678");
    try r.word(.rst_stream, 1, 8);
    try r.put(.goaway, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x00");
}

/// `n` mutations of the conversation, each on a new connection.
pub fn run(gpa: std.mem.Allocator, seed: u64, role: http2.connection.Role, n: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var storage: [2048]u8 = undefined;
    var peer: Peer = .{ .out = .fixed(&storage), .enc = try hpack.Encoder.init(gpa, 4096) };
    defer peer.enc.deinit(gpa);
    try conversation(&peer, role);
    const good = peer.out.buffered();
    const start: usize = if (role == .server) frame.client_preface.len + frame.header_len else frame.header_len;
    var buf: [4096]u8 = undefined;
    for (0..n) |_| {
        var len = good.len;
        @memcpy(buf[0..len], good);
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const at = start + r.uintLessThan(usize, len - start);
            switch (r.uintLessThan(u8, 4)) {
                0 => { // repeat a stretch
                    const more = @min(1 + r.uintLessThan(usize, 60), len - at, buf.len - len);
                    std.mem.copyBackwards(u8, buf[at + more ..][0 .. len - at], buf[at..len]);
                    len += more;
                },
                1 => buf[at] = r.int(u8) & 0x0f,
                else => buf[at] = r.int(u8),
            }
        }
        try hammer(gpa, role, buf[0..len], 1 + r.uintLessThan(usize, 200));
    }
}
