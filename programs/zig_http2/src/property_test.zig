//! Property and fuzz tests of the connection: a client and a server joined under random cuts,
//! and mutated conversations. A test binary of its own, so that it runs beside the others.

const std = @import("std");
const http2 = @import("http2");
const rig = @import("rig.zig");
const frame = http2.frame;
const testing = std.testing;
const gpa = testing.allocator;
const Connection = http2.Connection;
const Config = http2.Config;
const Event = http2.Event;
const Rig = rig.Rig;
const flag = frame.flag;
const clock = rig.clock;
const f = rig.f;
const get = rig.get;
const post = rig.post;
const ok = rig.ok;
const es = flag.end_stream;

// ---- client and server joined, random cuts ----

const Pair = struct {
    client: Connection,
    server: Connection,
    r: std.Random,
    wire: [65536]u8 = undefined,

    /// Move a random number of octets one way, in a random cut.
    fn move(p: *Pair, to_server: bool) !?Event {
        const from = if (to_server) &p.client else &p.server;
        const to = if (to_server) &p.server else &p.client;
        const out = from.pendingOutput();
        if (out.len == 0) return null;
        const max = if (p.r.boolean()) @min(out.len, 20) else out.len;
        const n = 1 + p.r.uintLessThan(usize, max);
        // Events point into the input, and `outputSent` gives that back to the sender.
        @memcpy(p.wire[0..@min(n, p.wire.len)], out[0..@min(n, p.wire.len)]);
        const got = try to.receive(p.wire[0..@min(n, p.wire.len)]);
        from.outputSent(got.consumed);
        return got.event;
    }
};

test "property: 300 connections of echoed requests under random cuts, windows and sizes" {
    var prng = std.Random.DefaultPrng.init(0x9113);
    const r = prng.random();
    var body: [50_000]u8 = undefined;
    r.bytes(&body);
    for (0..300) |_| {
        rig.fake_ms = 0;
        const windows = [_]u31{ 1, 100, 65535, 200_000 };
        const config: Config = .{
            .stream_window = windows[r.uintLessThan(usize, 4)],
            .header_table_size = r.uintLessThan(u32, 9000),
            .encoder_table_size = r.uintLessThan(u32, 9000),
            .max_output = 1 + r.uintLessThan(usize, 40_000),
            .overhead = .{ .burst = 1 << 30, .per_second = 0 },
        };
        const longest: usize = if (config.stream_window <= 100) 300 else body.len;
        var p: Pair = .{
            .client = try Connection.init(gpa, .client, config, clock),
            .server = try Connection.init(gpa, .server, config, clock),
            .r = r,
        };
        defer p.client.deinit();
        defer p.server.deinit();

        const n_streams = 1 + r.uintLessThan(usize, 8);
        const Side = struct { len: usize = 0, up: usize = 0, echoed: usize = 0, down: usize = 0, ended: bool = false, sent_end: bool = false, head: bool = false };
        var state: [8]Side = @splat(.{});
        for (state[0..n_streams]) |*s| {
            s.len = r.uintLessThan(usize, longest);
            _ = try p.client.open(&post, false);
        }
        var done: usize = 0;
        var steps: usize = 0;
        while (done < n_streams) : (steps += 1) {
            if (steps > 200_000) return error.Stuck;
            // Upload.
            const k = r.uintLessThan(usize, n_streams);
            const id: u31 = @intCast(2 * k + 1);
            const s = &state[k];
            if (s.up < s.len or !s.ended and s.up == s.len and s.len == 0) {
                const sent = p.client.sendData(id, body[s.up..s.len], true) catch |e| switch (e) {
                    error.StreamClosed => 0, // the end has gone
                    else => return e,
                };
                s.up += sent;
            }
            if (try p.move(true)) |e| switch (e) {
                .request => |q| try p.server.respond(q.stream, &ok, false),
                .data => |d| {
                    const t = &state[(d.stream - 1) / 2];
                    try testing.expectEqualSlices(u8, body[t.echoed..][0..d.bytes.len], d.bytes);
                    t.echoed += d.bytes.len;
                    t.ended = t.ended or d.end_stream;
                    try p.server.release(d.stream, d.bytes.len);
                },
                .settings, .window => {},
                else => return error.UnexpectedAtServer,
            };
            // Echo once the whole body is in.
            if (s.ended and !s.sent_end) {
                const from = s.down;
                const m = try p.server.sendData(id, body[from..s.len], true);
                s.down += m;
                s.sent_end = s.down == s.len; // all taken: the end went too
            }
            if (try p.move(false)) |e| switch (e) {
                .response => |q| state[(q.stream - 1) / 2].head = true,
                .data => |d| {
                    try p.client.release(d.stream, d.bytes.len);
                    if (d.end_stream) done += 1;
                },
                .settings, .window => {},
                else => return error.UnexpectedAtClient,
            };
        }
        for (state[0..n_streams]) |s| try testing.expectEqual(s.len, s.echoed);
        try testing.expectEqual(0, p.client.streamCount());
        try testing.expectEqual(0, p.server.streamCount());
        try testing.expectEqual(0, p.client.held + p.server.held);
    }
}

fn hammer(role: http2.connection.Role, bytes: []const u8, cut: usize) !void {
    rig.fake_ms = 0;
    var c = try Connection.init(gpa, role, .{ .max_concurrent_streams = 4, .max_header_list_size = 1024, .max_header_block = 1024 }, clock);
    defer c.deinit();
    if (role == .client) _ = try c.open(&get, true);
    var rest = bytes;
    while (rest.len > 0) {
        const got = try c.receive(rest[0..@min(rest.len, cut)]);
        try testing.expect(got.consumed > 0);
        rest = rest[got.consumed..];
        if (got.event) |e| switch (e) {
            .request => |q| c.respond(q.stream, &ok, q.stream % 4 == 1) catch {},
            .data => |d| {
                try c.release(d.stream, d.bytes.len);
                _ = c.sendData(d.stream, d.bytes, d.end_stream) catch 0;
            },
            else => {},
        };
        try testing.expect(c.count <= 4);
        try testing.expect(c.recv_window <= c.config.connection_window);
        try testing.expect(c.pendingOutput().len < 1 << 20);
    }
}

/// A valid conversation to mutate.
fn conversation(r: *Rig, role: http2.connection.Role) !void {
    if (role == .server) try r.in.appendSlice(gpa, frame.client_preface);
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

test "property: mutated conversations never crash or pass a bound (20000 a side)" {
    var prng = std.Random.DefaultPrng.init(0x44487);
    const r = prng.random();
    for ([_]http2.connection.Role{ .server, .client }) |role| {
        var peer = try Rig.raw(role, .{});
        defer peer.deinit();
        try conversation(&peer, role);
        const good = peer.in.items;
        const start: usize = if (role == .server) frame.client_preface.len + 9 else 9;
        const buf = try gpa.alloc(u8, good.len * 2);
        defer gpa.free(buf);
        for (0..20_000) |_| {
            var n = good.len;
            @memcpy(buf[0..n], good);
            for (0..1 + r.uintLessThan(usize, 4)) |_| {
                const at = start + r.uintLessThan(usize, n - start);
                switch (r.uintLessThan(u8, 4)) {
                    0 => { // repeat a stretch
                        const len = @min(1 + r.uintLessThan(usize, 60), n - at, buf.len - n);
                        std.mem.copyBackwards(u8, buf[at + len ..][0 .. n - at], buf[at..n]);
                        n += len;
                    },
                    1 => buf[at] = r.int(u8) & 0x0f,
                    else => buf[at] = r.int(u8),
                }
            }
            try hammer(role, buf[0..n], 1 + r.uintLessThan(usize, 200));
        }
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const pre = frame.client_preface.len;
    @memcpy(buf[0..pre], frame.client_preface);
    const n = smith.slice(buf[pre..]);
    const cut = 1 + @as(usize, smith.value(u8));
    try hammer(.server, buf[0 .. pre + n], cut);
    try hammer(.client, buf[pre..][0..n], cut);
}

test "fuzz: a peer's octets, to a server and a client" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x03\x01\x05\x00\x00\x00\x01\x82\x86\x84",
    } });
}
