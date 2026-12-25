//! A long-running, structure-aware fuzzer: `zig build soak`, then
//! `zig-out/bin/soak <mode> <first-seed> <seconds>`.
//!
//!     quic   both ends get packets sealed with the real keys, made of frames whose numbers
//!            sit near the edges of what the connection's state allows
//!     h3     the same peer writes HTTP/3 frames and QPACK instructions on its streams
//!     oom    honest HTTP/3 traffic over a bad link while allocations fail
//!     qpack  read lines of hex (encoder stream, stream, section), write what the decoder says
//!
//! Every run checks: nothing leaks, memory stays under a limit, `poll` ends, timers move on,
//! and an unproven address gets no more than three times what it sent. A failure names its seed.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const hostile = @import("hostile_test.zig");
const Sim = sim.Sim;
const h3 = quic.h3;
const Allocator = std.mem.Allocator;

/// Counts what is allocated, and fails on demand.
const Meter = struct {
    child: Allocator,
    used: usize = 0,
    peak: usize = 0,
    /// Allocations until the first failure; null never fails.
    fail_after: ?usize = null,
    /// Failures in a row once they start.
    failures: usize = 0,

    fn allocator(m: *Meter) Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn refuse(m: *Meter) bool {
        const n = m.fail_after orelse return false;
        if (n > 0) {
            m.fail_after = n - 1;
            return false;
        }
        if (m.failures == 0) {
            m.fail_after = null;
            return false;
        }
        m.failures -= 1;
        return true;
    }
    fn add(m: *Meter, new: usize, old: usize) void {
        m.used = m.used + new - old;
        m.peak = @max(m.peak, m.used);
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        if (m.refuse()) return null;
        const p = m.child.rawAlloc(len, a, ra) orelse return null;
        m.add(len, 0);
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        if (len > mem.len and m.refuse()) return false;
        if (!m.child.rawResize(mem, a, len, ra)) return false;
        m.add(len, mem.len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        if (len > mem.len and m.refuse()) return null;
        const p = m.child.rawRemap(mem, a, len, ra) orelse return null;
        m.add(len, mem.len);
        return p;
    }
    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        m.child.rawFree(mem, a, ra);
        m.used -= mem.len;
    }
};

const max_memory = 96 << 20;

const Stats = struct { runs: u64 = 0, actions: u64 = 0, closed: u64 = 0, codes: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty };

/// Percentage of numbers and frames that a real peer would not send. Low values keep a
/// connection alive long enough to get into deeper states.
var wildness: u8 = 100;

fn wild(r: std.Random) bool {
    return r.uintLessThan(u8, 100) < wildness;
}

/// Numbers near `around`, near zero, near a power of two, or anything.
fn number(r: std.Random, around: u64) u64 {
    if (!wild(r)) return around -| (1 + r.uintLessThan(u64, 5));
    const v = switch (r.uintLessThan(u8, 8)) {
        0...3 => around +% r.uintLessThan(u64, 5) -% 2,
        4 => r.uintLessThan(u64, 6),
        5 => (@as(u64, 1) << r.uintLessThan(u6, 62)) +% r.uintLessThan(u64, 3) -% 1,
        6 => quic.wire.max_varint - r.uintLessThan(u64, 4),
        else => r.int(u64),
    };
    return v & quic.wire.max_varint;
}

fn streamId(r: std.Random, from: *const quic.Connection, both_ways: bool) u64 {
    if (!wild(r)) return r.uintLessThan(u64, 6) << 2 | @intFromBool(from.role == .server) | (if (both_ways) 0 else @as(u64, r.uintLessThan(u64, 2)) << 1);
    const n = if (r.uintLessThan(u8, 10) == 0) number(r, 100) else r.uintLessThan(u64, 5);
    return ((n << 2) | r.uintLessThan(u64, 4)) & quic.wire.max_varint;
}

/// One frame from `from`, which `to` will read.
fn writeFrame(r: std.Random, w: *quic.wire.Writer, from: *quic.Connection, to: *quic.Connection) !void {
    var data: [1100]u8 = undefined;
    const sp = &to.spaces[2];
    switch (r.uintLessThan(u8, 24)) {
        0 => {
            // An ACK put together by hand, so that its ranges need not make sense.
            try w.varint(if (r.boolean()) 2 else 3);
            const ecn = w.written()[w.written().len - 1] == 3;
            const largest = number(r, sp.next_pn);
            const count = if (wild(r)) r.uintLessThan(u64, 40) else 0;
            try w.varint(largest);
            try w.varint(number(r, 0));
            try w.varint(count);
            try w.varint(if (r.boolean()) r.uintAtMost(u64, @min(largest, 20)) else number(r, largest));
            for (0..count) |_| {
                try w.varint(if (r.uintLessThan(u8, 30) > 0) r.uintLessThan(u64, 3) else number(r, largest));
                try w.varint(if (r.uintLessThan(u8, 30) > 0) r.uintLessThan(u64, 3) else number(r, largest));
            }
            if (ecn) for (0..3) |_| try w.varint(number(r, sp.next_pn));
        },
        1 => try quic.frame.write(w, .{ .reset_stream = .{ .id = streamId(r, from, false), .code = number(r, 0), .final_size = number(r, 1000) } }),
        2 => try quic.frame.write(w, .{ .stop_sending = .{ .id = streamId(r, from, true), .code = number(r, 0) } }),
        3 => if (wild(r)) {
            const b = data[0..r.uintLessThan(usize, 40)];
            r.bytes(b);
            if (b.len > 4 and r.boolean()) b[0..4].* = .{ if (r.boolean()) 4 else 24, 0, 0, @intCast(b.len - 4) };
            try quic.frame.write(w, .{ .crypto = .{ .offset = number(r, sp.crypto_recv.base), .data = b } });
        },
        4...9 => {
            const b = data[0..r.uintLessThan(usize, 200)];
            @memset(b, 'x');
            const off = if (!wild(r)) r.uintLessThan(u64, 3000) else switch (r.uintLessThan(u8, 6)) {
                0 => number(r, 1 << 20),
                1 => number(r, 1000),
                else => r.uintLessThan(u64, 3000),
            };
            try quic.frame.writeStream(w, .{ .id = streamId(r, from, false), .offset = off, .fin = r.uintLessThan(u8, if (wild(r)) 6 else 60) == 0, .data = b });
        },
        10 => try quic.frame.write(w, .{ .max_data = number(r, 1 << 22) }),
        11 => try quic.frame.write(w, .{ .max_stream_data = .{ .id = streamId(r, from, true), .max = number(r, 1 << 20) } }),
        12 => try quic.frame.write(w, if (r.boolean()) .{ .max_streams_bidi = number(r, 100) } else .{ .max_streams_uni = number(r, 100) }),
        13 => try quic.frame.write(w, .{ .data_blocked = number(r, 0) }),
        14 => try quic.frame.write(w, .{ .stream_data_blocked = .{ .id = streamId(r, from, false), .limit = number(r, 0) } }),
        15 => try quic.frame.write(w, if (r.boolean()) .{ .streams_blocked_bidi = number(r, 100) } else .{ .streams_blocked_uni = number(r, 100) }),
        16, 17 => if (wild(r) or r.uintLessThan(u8, 10) == 0) {
            const seq = number(r, from.local_cids.next_seq);
            var cid: quic.packet.ConnId = .{ .buf = @splat(0), .len = @intCast(1 + r.uintLessThan(u8, 20)) };
            r.bytes(cid.buf[0..cid.len]);
            if (r.boolean()) {
                const known = from.local_cids.list[0].cid;
                cid = known;
            }
            try quic.frame.write(w, .{ .new_connection_id = .{ .seq = seq, .retire_prior_to = if (r.boolean()) 0 else @min(seq, number(r, seq)), .cid = cid, .reset_token = @splat(r.int(u8) & 3) } });
        },
        18 => if (wild(r) or r.uintLessThan(u8, 5) == 0) try quic.frame.write(w, .{ .retire_connection_id = number(r, to.local_cids.next_seq -| 1) }),
        19, 20 => try quic.frame.write(w, .{ .path_challenge = @splat(r.int(u8)) }),
        21 => try quic.frame.write(w, .{ .path_response = @splat(r.int(u8)) }),
        22 => if (wild(r)) {
            const b = data[0..r.uintLessThan(usize, 20)];
            r.bytes(b);
            try w.bytes(b);
        },
        else => try quic.frame.write(w, .ping),
    }
}

const Failure = error{ Memory, PollNeverEnds, TimerStuck, Amplified };

/// Everything `s` has to send, counted against what each strange address sent.
fn drain(s: *Sim, strange_in: *[4]u64, strange_out: *[4]u64) !void {
    var buf: [quic.Config.max_datagram_limit]u8 = undefined;
    var n: usize = 0;
    while (s.client.poll(s.now, &buf)) |d| {
        n += 1;
        if (n > 100_000) return error.PollNeverEnds;
        try s.send(true, s.client_addr, d.to, d.bytes);
    }
    while (s.server.poll(s.now, &buf)) |d| {
        n += 1;
        if (n > 100_000) return error.PollNeverEnds;
        if (d.to.port >= 50_000 and d.to.port < 50_004) {
            strange_out[d.to.port - 50_000] += d.bytes.len;
            if (strange_out[d.to.port - 50_000] > 3 * strange_in[d.to.port - 50_000]) return error.Amplified;
        } else try s.send(false, s.server_addr, d.to, d.bytes);
    }
}

fn checkTimers(s: *Sim, in: *[4]u64, out: *[4]u64) !void {
    for (0..50) |_| {
        const c = s.client.deadline(s.now);
        const v = s.server.deadline(s.now);
        if ((c == null or c.? > s.now) and (v == null or v.? > s.now)) return;
        s.client.onTimeout(s.now);
        s.server.onTimeout(s.now);
        try drain(s, in, out);
    }
    return error.TimerStuck;
}

fn appCalls(r: std.Random, c: *quic.Connection, ids: *std.ArrayList(u64), gpa: Allocator) !void {
    var buf: [5000]u8 = undefined;
    while (c.nextEvent()) |ev| switch (ev) {
        .readable => |id| {
            if (r.uintLessThan(u8, 4) > 0) _ = c.read(id, buf[0..r.uintLessThan(usize, buf.len)]) catch {};
            if (ids.items.len < 50) try ids.append(gpa, id);
        },
        else => {},
    };
    if (r.uintLessThan(u8, 6) == 0) if (c.open(if (r.boolean()) .bidi else .uni)) |id| {
        if (ids.items.len < 50) try ids.append(gpa, id);
    } else |_| {};
    if (ids.items.len == 0) return;
    const id = ids.items[r.uintLessThan(usize, ids.items.len)];
    @memset(&buf, 'y');
    switch (r.uintLessThan(u8, 12)) {
        0...3 => _ = c.write(id, buf[0..r.uintLessThan(usize, buf.len)]) catch {},
        4, 5 => _ = c.read(id, buf[0..r.uintLessThan(usize, buf.len)]) catch {},
        6 => c.finishStream(id) catch {},
        7 => c.resetStream(id, r.uintLessThan(u64, 9)) catch {},
        8 => c.stopSending(id, r.uintLessThan(u64, 9)) catch {},
        9 => c.wantRoom(id),
        10 => c.ping(),
        else => _ = c.updateKeys(),
    }
}

fn connect(meter: *Meter, gpa: Allocator, seed: u64, h3_alpn: bool) !*Sim {
    _ = h3_alpn;
    const s = try Sim.create(gpa, .{ .seed = seed, .connection_gpa = meter.allocator(), .suites = &.{if (seed % 3 == 0) .chacha20_poly1305_sha256 else .aes_128_gcm_sha256} });
    errdefer s.destroy();
    while (!s.client.isConfirmed()) if (!try s.step()) return error.NoHandshake;
    return s;
}

fn quicRun(gpa: Allocator, seed: u64, stats: *Stats) !void {
    var meter: Meter = .{ .child = gpa };
    const s = try connect(&meter, gpa, seed, false);
    defer s.destroy();
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    const r = prng.random();
    var ids: [2]std.ArrayList(u64) = .{ .empty, .empty };
    defer for (&ids) |*l| l.deinit(gpa);
    var in: [4]u64 = @splat(0);
    var out: [4]u64 = @splat(0);
    const server = s.accepted();
    var buf: [3000]u8 = undefined;
    var payload: [1400]u8 = undefined;
    wildness = ([_]u8{ 0, 1, 3, 25 })[r.uintLessThan(usize, 4)];
    // Streams the honest ends know of too: answers to forged data on them are no violation.
    for (0..6) |_| for ([_]*quic.Connection{ s.client, server }) |c| {
        _ = try c.open(.bidi);
        _ = try c.open(.uni);
    };
    const frames_max = 1 + r.uintLessThan(usize, 8);
    for (0..100 + r.uintLessThan(usize, 600)) |_| {
        stats.actions += 1;
        by_wildness[wildness] += 1;
        if (s.server.connections().len == 0 or server.isDone() or s.client.isDone()) break;
        switch (r.uintLessThan(u8, 10)) {
            0...4 => {
                const to_server = r.uintLessThan(u8, 4) > 0;
                const from, const to = if (to_server) .{ s.client, server } else .{ server, s.client };
                if (from.closed != null or to.closed != null) break;
                var w: quic.wire.Writer = .init(&payload);
                for (0..1 + r.uintLessThan(usize, frames_max)) |_| {
                    const at = w.written().len;
                    // A frame without room is left out whole.
                    writeFrame(r, &w, from, to) catch {
                        w = .init(&payload);
                        w.pos = at;
                    };
                }
                if (w.written().len < 4) try w.bytes(&.{ 0, 0, 0, 0 });
                if (r.uintLessThan(u8, 40) == 0) _ = from.updateKeys();
                const pkt = try hostile.seal(from, .application, w.written(), if (wild(r) and r.uintLessThan(u8, 100) == 0) 0x18 else 0, &buf);
                if (r.uintLessThan(u8, 60) == 0) pkt[r.uintLessThan(usize, pkt.len)] ^= 1;
                var who = if (to_server) s.client_addr else s.server_addr;
                if (to_server and r.uintLessThan(u8, 12) == 0) {
                    const i = r.uintLessThan(u16, 4);
                    who = sim.address(9, 50_000 + i);
                    in[i] += pkt.len;
                }
                if (to_server) s.server.receive(s.now, who, pkt) else s.client.receive(s.now, who, pkt);
            },
            5, 6 => try appCalls(r, s.client, &ids[0], gpa),
            7 => try appCalls(r, server, &ids[1], gpa),
            else => for (0..1 + r.uintLessThan(usize, 6)) |_| {
                try drain(s, &in, &out);
                if (!try s.stepBefore(s.now + 200_000)) break;
                if (s.server.connections().len == 0) break;
            },
        }
        if (s.server.connections().len == 0) break;
        try drain(s, &in, &out);
        try checkTimers(s, &in, &out);
        if (meter.used > max_memory) return error.Memory;
    }
    if (s.client.closed) |c| {
        stats.closed += 1;
        const g = try stats.codes.getOrPutValue(gpa, c.code, 0);
        g.value_ptr.* += 1;
    }
}

const names = [_][]const u8{ ":method", ":path", ":scheme", ":authority", ":status", ":protocol", "content-length", "host", "te", "x-a", "Upper", "connection", "cookie", "" };
const values = [_][]const u8{ "GET", "CONNECT", "HEAD", "/", "https", "quic.test", "200", "204", "100", "5", "0", "trailers", "a b", "\r\n", "" };

fn section(r: std.Random, w: *quic.wire.Writer) !void {
    var fields: [12]h3.Field = undefined;
    var n: usize = 0;
    // Mostly a request that is right, then something added or taken away.
    for ([_]h3.Field{ .{ .name = ":method", .value = "GET" }, .{ .name = ":scheme", .value = "https" }, .{ .name = ":authority", .value = "quic.test" }, .{ .name = ":path", .value = "/" } }) |f| {
        if (wild(r) and r.boolean()) continue;
        fields[n] = f;
        n += 1;
    }
    if (wild(r) or r.uintLessThan(u8, 6) == 0) for (0..r.uintLessThan(usize, 4)) |_| {
        fields[n] = .{ .name = names[r.uintLessThan(usize, names.len)], .value = values[r.uintLessThan(usize, values.len)] };
        n += 1;
    };
    if (r.uintLessThan(u8, if (wild(r)) 4 else 60) == 0) {
        // References into a dynamic table that may not be there.
        try w.bytes(&.{ r.uintLessThan(u8, 12), r.int(u8) & 0x83 });
        for (0..1 + r.uintLessThan(usize, 5)) |_| try w.bytes(&.{switch (r.uintLessThan(u8, 3)) {
            0 => 0x80 | r.uintLessThan(u8, 8),
            1 => 0x10 | r.uintLessThan(u8, 4),
            else => 0xc0 | r.uintLessThan(u8, 63),
        }});
        return;
    }
    try w.bytes(&.{ 0, 0 });
    for (fields[0..n]) |f| {
        // Literal name and value, both short enough for one length byte.
        if (f.name.len < 7) try w.bytes(&.{0x20 | @as(u8, @intCast(f.name.len))}) else try w.bytes(&.{ 0x27, @intCast(f.name.len - 7) });
        try w.bytes(f.name);
        try w.bytes(&.{@intCast(f.value.len)});
        try w.bytes(f.value);
    }
}

fn h3Bytes(r: std.Random, w: *quic.wire.Writer) !void {
    var inner: [400]u8 = undefined;
    var iw: quic.wire.Writer = .init(&inner);
    const types = [_]u64{ 0, 0, 1, 1, 1, 3, 4, 4, 5, 7, 13, 0x21, 0x40, 2, 9, 0xf0700 };
    const t = types[r.uintLessThan(usize, types.len)];
    switch (t) {
        1 => section(r, &iw) catch {},
        4 => for (0..r.uintLessThan(usize, 5)) |_| {
            try iw.varint(([_]u64{ 1, 6, 7, 8, 0x21, 2, 0x4040 })[r.uintLessThan(usize, 7)]);
            try iw.varint(number(r, 4096));
        },
        3, 7, 13 => try iw.varint(number(r, 4)),
        else => {
            var junk: [60]u8 = undefined;
            r.bytes(&junk);
            try iw.bytes(junk[0..r.uintLessThan(usize, junk.len)]);
        },
    }
    try w.varint(t);
    try w.varint(if (r.uintLessThan(u8, 25) == 0) number(r, iw.written().len) else iw.written().len);
    try w.bytes(iw.written());
}

fn qpackBytes(r: std.Random, w: *quic.wire.Writer) !void {
    switch (r.uintLessThan(u8, 8)) {
        0 => try w.bytes(&.{ 0x3f, r.int(u8), r.uintLessThan(u8, 32) }),
        1...3 => try w.bytes(&.{ 0x43, 'a', 'b', 'c', 2, 'x', 'y' }),
        4 => try w.bytes(&.{ 0xc0 | r.uintLessThan(u8, 63), 1, 'v' }),
        5 => try w.bytes(&.{ 0x80 | r.uintLessThan(u8, 4), 1, 'w' }),
        6 => try w.bytes(&.{r.uintLessThan(u8, 6)}),
        else => try w.bytes(&.{ r.int(u8), r.int(u8) }),
    }
}

fn h3App(r: std.Random, h: *h3.Connection, ids: *std.ArrayList(u64), gpa: Allocator) !void {
    var buf: [3000]u8 = undefined;
    while (h.nextEvent()) |ev| switch (ev) {
        .headers, .trailers => |m| if (ids.items.len < 60) try ids.append(gpa, m.id),
        .body => |id| if (r.uintLessThan(u8, 4) > 0) {
            _ = h.readBody(id, buf[0..r.uintLessThan(usize, buf.len)]) catch {};
        },
        else => {},
    };
    if (h.q.role == .client and r.uintLessThan(u8, 3) == 0) {
        if (h.sendRequest(&.{ .{ .name = ":method", .value = "POST" }, .{ .name = ":scheme", .value = "https" }, .{ .name = ":authority", .value = "quic.test" }, .{ .name = ":path", .value = "/x" }, .{ .name = "x-long", .value = "0123456789abcdef" } }, r.boolean())) |id| {
            if (ids.items.len < 60) try ids.append(gpa, id);
        } else |_| {}
    }
    if (ids.items.len == 0) return;
    const id = ids.items[r.uintLessThan(usize, ids.items.len)];
    @memset(&buf, 'z');
    switch (r.uintLessThan(u8, 14)) {
        0...2 => if (h.q.role == .server) h.sendResponse(id, &.{ .{ .name = ":status", .value = if (r.uintLessThan(u8, 5) == 0) "103" else "200" }, .{ .name = "x-r", .value = "abcdefgh" } }, r.uintLessThan(u8, 5) == 0) catch {},
        3...6 => _ = h.sendBody(id, buf[0..r.uintLessThan(usize, buf.len)]) catch {},
        7 => h.sendTrailers(id, &.{.{ .name = "x-t", .value = "1" }}) catch {},
        8 => h.finish(id) catch {},
        9 => h.cancel(id, .request_cancelled),
        10, 11 => _ = h.readBody(id, &buf) catch {},
        12 => if (r.uintLessThan(u8, 20) == 0) h.goaway() catch {},
        else => _ = h.bodyRoom(id),
    }
}

/// `victim_is_server`: which side runs HTTP/3; the other end writes bytes by hand.
fn h3Run(gpa: Allocator, seed: u64, stats: *Stats) !void {
    var meter: Meter = .{ .child = gpa };
    const s = try connect(&meter, gpa, seed, true);
    defer s.destroy();
    var prng: std.Random.DefaultPrng = .init(seed ^ 0xa3);
    const r = prng.random();
    const server = s.accepted();
    const victim, const peer = if (seed % 2 == 0) .{ server, s.client } else .{ s.client, server };
    var h: h3.Connection = .init(meter.allocator(), victim, .{ .qpack_blocked_streams = 4 });
    defer h.deinit();
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(gpa);
    var stages: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer stages.deinit(gpa);
    var peer_streams: std.ArrayList(u64) = .empty;
    defer peer_streams.deinit(gpa);
    var in: [4]u64 = @splat(0);
    var out: [4]u64 = @splat(0);

    const control = try peer.open(.uni);
    _ = try peer.write(control, &.{ 0, 4, 5, 1, 0x40, 200, 7, 4 });
    const encoder = try peer.open(.uni);
    _ = try peer.write(encoder, &.{ 2, 0x3f, 0xe1, 0x01 });
    const decoder = try peer.open(.uni);
    _ = try peer.write(decoder, &.{3});
    var buf: [2000]u8 = undefined;
    const rude = r.uintLessThan(u8, 3) == 0;
    wildness = if (rude) 30 else 1;
    for (0..100 + r.uintLessThan(usize, 400)) |_| {
        stats.actions += 1;
        if (s.server.connections().len == 0 or victim.closed != null or peer.closed != null) break;
        var w: quic.wire.Writer = .init(&buf);
        switch (r.uintLessThan(u8, 12)) {
            0, 1 => if (peer.role == .server) {} else if (peer.open(.bidi)) |id| {
                try peer_streams.append(gpa, id);
            } else |_| {},
            2...6 => if (peer_streams.items.len > 0) {
                const id = peer_streams.items[r.uintLessThan(usize, peer_streams.items.len)];
                const seen = try stages.getOrPutValue(gpa, id, 0);
                seen.value_ptr.* += 1;
                if (seen.value_ptr.* > 1 and !wild(r) and r.uintLessThan(u8, 15) > 0) {
                    try w.bytes(&.{ 0, 5, 'h', 'e', 'l', 'l', 'o' });
                } else if (seen.value_ptr.* == 1 or r.uintLessThan(u8, 3) > 0) {
                    try w.varint(1);
                    var inner: [400]u8 = undefined;
                    var iw: quic.wire.Writer = .init(&inner);
                    (if (peer.role == .server and !wild(r)) iw.bytes(&.{ 0, 0, 0xd9 }) else section(r, &iw)) catch {};
                    try w.varint(iw.written().len);
                    try w.bytes(iw.written());
                } else h3Bytes(r, &w) catch {};
                const cut = if (r.uintLessThan(u8, if (wild(r)) 3 else 80) == 0) r.uintAtMost(usize, w.written().len) else w.written().len;
                _ = peer.write(id, w.written()[0..cut]) catch {};
                switch (r.uintLessThan(u8, 12)) {
                    0, 1 => peer.finishStream(id) catch {},
                    2 => peer.resetStream(id, 0x10c) catch {},
                    3 => peer.stopSending(id, 0x10c) catch {},
                    else => {},
                }
            },
            7 => {
                if (wild(r)) try qpackBytes(r, &w) else try w.bytes(&.{ 0x43, 'a', 'b', 'c', 2, 'x', 'y' });
                _ = peer.write(encoder, w.written()) catch {};
            },
            8 => if (rude) {
                h3Bytes(r, &w) catch {};
                _ = peer.write(if (r.boolean()) control else decoder, w.written()) catch {};
            },
            9 => if (rude and r.uintLessThan(u8, 4) == 0) if (peer.open(.uni)) |id| {
                try w.varint(number(r, 2));
                _ = peer.write(id, w.written()) catch {};
            } else |_| {},
            else => {},
        }
        // The victim's own requests are answered with the same kind of bytes.
        while (peer.nextEvent()) |ev| if (ev == .readable) {
            var sink: [4000]u8 = undefined;
            if (peer.read(ev.readable, &sink)) |_| {} else |_| {}
            if (ev.readable & 2 == 0 and peer_streams.items.len < 200) try peer_streams.append(gpa, ev.readable);
        };
        for (0..r.uintLessThan(usize, 6)) |_| {
            if (!try s.stepBefore(s.now + 50_000)) break;
        }
        if (s.server.connections().len == 0) break;
        while (victim.nextEvent()) |ev| h.onQuic(s.now, ev);
        try h3App(r, &h, &ids, gpa);
        try drain(s, &in, &out);
        try checkTimers(s, &in, &out);
        if (meter.used > max_memory) return error.Memory;
    }
    // An application may go on for a while before it hears of the end.
    for (0..20) |_| try h3App(r, &h, &ids, gpa);
    if (victim.closed) |c| {
        stats.closed += 1;
        const g = try stats.codes.getOrPutValue(gpa, c.code, 0);
        g.value_ptr.* += 1;
    }
}

fn oomRun(gpa: Allocator, seed: u64, stats: *Stats) !void {
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x00e);
    const r = prng.random();
    var meter: Meter = .{ .child = gpa, .fail_after = r.uintLessThan(usize, 900), .failures = 1 + r.uintLessThan(usize, 3) };
    const mg = meter.allocator();
    const s = Sim.create(gpa, .{ .seed = seed, .connection_gpa = mg, .suites = &.{.aes_128_gcm_sha256}, .link = .{ .loss = 20, .duplicate = 20, .reorder = 50 } }) catch |e| switch (e) {
        error.OutOfMemory => return,
        else => return e,
    };
    defer s.destroy();
    var client: h3.Connection = .init(mg, s.client, .{});
    defer client.deinit();
    var server: ?h3.Connection = null;
    defer if (server) |*h| h.deinit();
    var ids: [2]std.ArrayList(u64) = .{ .empty, .empty };
    defer for (&ids) |*l| l.deinit(gpa);
    var in: [4]u64 = @splat(0);
    var out: [4]u64 = @splat(0);
    for (0..900) |_| {
        stats.actions += 1;
        while (s.server.nextEvent()) |x| {
            if (server == null) server = .init(mg, x.connection, .{});
            server.?.onQuic(s.now, x.event);
            try h3App(r, &server.?, &ids[1], gpa);
            // The endpoint frees the connection after this event.
            if (x.event == .closed) {
                server.?.deinit();
                server = null;
                return;
            }
        }
        while (s.client.nextEvent()) |x| client.onQuic(s.now, x);
        if (s.client.isDone()) break;
        try h3App(r, &client, &ids[0], gpa);
        if (server) |*h| try h3App(r, h, &ids[1], gpa);
        try drain(s, &in, &out);
        try checkTimers(s, &in, &out);
        if (!try s.stepBefore(s.now + 100_000)) {}
        if (meter.used > max_memory) return error.Memory;
    }
}

fn qpackMode(gpa: Allocator, io: std.Io) !void {
    var in_buf: [1 << 16]u8 = undefined;
    var out_buf: [1 << 16]u8 = undefined;
    var in: std.Io.File.Reader = .init(.stdin(), io, &in_buf);
    var out: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    while (try in.interface.takeDelimiter('\n')) |line| {
        var d: quic.qpack.Decoder = .init(gpa, 256, 1 << 16);
        defer d.deinit();
        var parts = std.mem.splitScalar(u8, line, ' ');
        var raw: [2][4096]u8 = undefined;
        const enc = try std.fmt.hexToBytes(&raw[0], parts.next().?);
        const sec = try std.fmt.hexToBytes(&raw[1], parts.next().?);
        if (d.onEncoderStream(enc)) |_| {
            var sct: quic.qpack.Section = .{};
            defer sct.deinit(gpa);
            if (d.decode(0, sec, &sct)) |res| switch (res) {
                .done => {
                    try out.interface.writeAll("ok");
                    for (sct.fields.items) |f| try out.interface.print(" {x}:{x}", .{ f.name, f.value });
                },
                else => try out.interface.writeAll("blocked"),
            } else |_| try out.interface.writeAll("bad-section");
        } else |_| try out.interface.writeAll("bad-encoder");
        try out.interface.writeAll("\n");
    }
    try out.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.Usage;
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    if (std.mem.eql(u8, args[1], "qpack")) return qpackMode(debug.allocator(), init.io);
    if (args.len < 4) return error.Usage;
    const run = inline for (.{ .{ "quic", quicRun }, .{ "h3", h3Run }, .{ "oom", oomRun } }) |m| {
        if (std.mem.eql(u8, args[1], m[0])) break @as(*const fn (Allocator, u64, *Stats) anyerror!void, m[1]);
    } else return error.Usage;
    var seed = try std.fmt.parseInt(u64, args[2], 10);
    const end = quic.udp.now() + 1_000_000 * try std.fmt.parseInt(u64, args[3], 10);
    var stats: Stats = .{};
    var said = quic.udp.now();
    while (quic.udp.now() < end or stats.runs == 0) : (seed += 1) {
        if (quic.udp.now() > said + 20_000_000) {
            said = quic.udp.now();
            std.debug.print("{s} seed {d}: {d} runs, {d} actions\n", .{ args[1], seed, stats.runs, stats.actions });
        }
        // Known before a crash, too.
        current_seed = seed;
        var heap: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
        run(heap.allocator(), seed, &stats) catch |e| {
            std.debug.print("FAILED {s} seed {d}: {t}\n", .{ args[1], seed, e });
            return e;
        };
        // The codes' map lives as long as the statistics; everything else must be gone.
        if (stats.codes.capacity() > 0) {
            for (stats.codes.keys(), stats.codes.values()) |k, v| {
                const g = try totals.getOrPutValue(debug.allocator(), k, 0);
                g.value_ptr.* += v;
            }
            stats.codes.deinit(heap.allocator());
            stats.codes = .empty;
        }
        if (heap.deinit() == .leak) {
            std.debug.print("FAILED {s} seed {d}: leak\n", .{ args[1], seed });
            return error.Leak;
        }
        stats.runs += 1;
    }
    std.debug.print("ok {s}: {d} runs, {d} actions, {d} ended by an error:", .{ args[1], stats.runs, stats.actions, stats.closed });
    for (totals.keys(), totals.values()) |k, v| std.debug.print(" {x}={d}", .{ k, v });
    std.debug.print("\n   actions by wildness:", .{});
    for (by_wildness, 0..) |n, i| if (n > 0) std.debug.print(" {d}%={d}", .{ i, n });
    std.debug.print("\n", .{});
}

var totals: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty;
var current_seed: u64 = 0;
var by_wildness: [101]u64 = @splat(0);

pub const panic = std.debug.FullPanic(struct {
    fn call(msg: []const u8, ra: ?usize) noreturn {
        std.debug.print("PANIC at seed {d}\n", .{current_seed});
        std.debug.defaultPanic(msg, ra);
    }
}.call);
