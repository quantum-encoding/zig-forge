//! Property and fuzz tests of the connection: a client and a server joined under random cuts,
//! and mutated conversations. A test binary of its own, so that it runs beside the others.

const std = @import("std");
const http2 = @import("http2");
const rig = @import("rig.zig");
const hostile = @import("hostile.zig");
const frame = http2.frame;
const testing = std.testing;
const gpa = testing.allocator;
const Connection = http2.Connection;
const Config = http2.Config;
const Event = http2.Event;
const clock = rig.clock;
const post = rig.post;
const ok = rig.ok;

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

test "property: mutated conversations never crash or pass a bound (20000 a side)" {
    // The testing allocator would take most of the time; leaks are looked for in the test above
    // and by the allocation-failure tests.
    try hostile.run(std.heap.smp_allocator, 0x44487, .server, 20_000);
    try hostile.run(std.heap.smp_allocator, 0x44487, .client, 20_000);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const pre = frame.client_preface.len;
    @memcpy(buf[0..pre], frame.client_preface);
    const n = smith.slice(buf[pre..]);
    const cut = 1 + @as(usize, smith.value(u8));
    try hostile.hammer(gpa, .server, buf[0 .. pre + n], cut);
    try hostile.hammer(gpa, .client, buf[pre..][0..n], cut);
}

test "fuzz: a peer's octets, to a server and a client" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x03\x01\x05\x00\x00\x00\x01\x82\x86\x84",
    } });
}
