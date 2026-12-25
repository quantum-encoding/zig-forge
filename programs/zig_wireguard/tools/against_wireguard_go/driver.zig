//! Line protocol around wg.Device, for tests that play it against wireguard-go under a virtual clock.
const std = @import("std");
const wg = @import("zig_wireguard");
const Io = std.Io;
var prng: std.Random.DefaultPrng = undefined;
fn fill(_: *anyopaque, b: []u8) error{EntropyUnavailable}!void {
    prng.random().bytes(b);
}
const random: wg.Random = .{ .context = @constCast(&{}), .fillFn = fill };
fn hex(comptime n: usize, s: []const u8) ![n]u8 {
    var o: [n]u8 = undefined;
    if ((try std.fmt.hexToBytes(&o, s)).len != n) return error.Bad;
    return o;
}
var devs: [16]?wg.Device = @splat(null);
var out: [66000]u8 = undefined;
var in: [66000]u8 = undefined;
fn drain(d: *wg.Device, now: wg.Now, w: *Io.Writer) !void {
    while (try d.pollTransmit(now, &out)) |t| {
        try w.writeAll("t ");
        try wg.config.writeEndpoint(w, t.to);
        try w.print(" {x}\n", .{t.bytes});
    }
    if (d.nextDeadline()) |x| try w.print("d {d}\n.\n", .{x}) else try w.writeAll("d -\n.\n");
}
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var ib: [300000]u8 = undefined;
    var ob: [300000]u8 = undefined;
    var rf = Io.File.stdin().reader(init.io, &ib);
    var wf = Io.File.stdout().writerStreaming(init.io, &ob);
    const r = &rf.interface;
    const w = &wf.interface;
    prng = .init(1);
    var replay: wg.replay.Window = .{};
    var trie: wg.allowed_ips.AllowedIps = .{};
    var limiter = try wg.ratelimit.RateLimiter.init(gpa, 1 << 16, @splat(3));
    defer {
        for (&devs) |*d| if (d.*) |*x| x.deinit();
        trie.deinit(gpa);
        limiter.deinit(gpa);
    }
    while (try r.takeDelimiter('\n')) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const c = it.next() orelse continue;
        switch (c[0]) {
            'X' => prng = .init(try std.fmt.parseInt(u64, it.next().?, 10)),
            // direct component comparisons
            'r' => replay = .{},
            'c' => {
                try w.print("{d}\n", .{@intFromBool(replay.accept(try std.fmt.parseInt(u64, it.next().?, 10), wg.wire.reject_after_messages))});
                try w.flush();
            },
            'i', 'e', 'p', 'l' => {
                const peer: wg.PeerId = @fromBackingInt(try std.fmt.parseInt(u32, it.next().?, 10));
                switch (c[0]) {
                    'i' => try trie.insert(gpa, try wg.config.parsePrefix(it.next().?), peer),
                    'e' => _ = trie.remove(gpa, try wg.config.parsePrefix(it.next().?), peer),
                    'p' => trie.removePeer(gpa, peer),
                    else => {
                        const g = trie.lookup((try wg.config.parsePrefix(it.next().?)).ip);
                        if (g) |x| try w.print("{d}\n", .{@backingInt(x)}) else try w.writeAll("-\n");
                        try w.flush();
                    },
                }
            },
            'a' => {
                const t = try std.fmt.parseInt(u64, it.next().?, 10);
                try w.print("{d}\n", .{@intFromBool(limiter.allow(t, try wg.config.parseEndpoint(it.next().?)))});
                try w.flush();
            },
            else => {
                const id = try std.fmt.parseInt(usize, it.next().?, 10);
                const mono = try std.fmt.parseInt(u64, it.next().?, 10);
                // the same clock for both, as Go's bubble has
                const now: wg.Now = .{ .mono = mono, .unix_seconds = mono / 1_000_000_000, .unix_nanos = @intCast(mono % 1_000_000_000) };
                switch (c[0]) {
                    'N' => {
                        if (devs[id]) |*d| d.deinit();
                        devs[id] = try .init(gpa, .{ .private_key = try hex(32, it.next().?), .random = random, .load_threshold = try std.fmt.parseInt(u32, it.next().?, 10) });
                    },
                    'P' => {
                        const pk = try hex(32, it.next().?);
                        const psk = try hex(32, it.next().?);
                        const ep = it.next().?;
                        _ = try devs[id].?.addPeer(now, .{ .public_key = pk, .preshared_key = psk, .endpoint = if (ep[0] == '-') null else try wg.config.parseEndpoint(ep), .persistent_keepalive = try std.fmt.parseInt(u16, it.next().?, 10) });
                    },
                    'A' => {
                        const p = try std.fmt.parseInt(u32, it.next().?, 10);
                        try devs[id].?.addAllowedIp(@fromBackingInt(p), try wg.config.parsePrefix(it.next().?));
                    },
                    'R' => {
                        const from = try wg.config.parseEndpoint(it.next().?);
                        const m = try std.fmt.hexToBytes(&in, it.next() orelse "");
                        switch (try devs[id].?.receive(now, from, m, &out)) {
                            .none => try w.writeAll("o none\n"),
                            .packet => |p| try w.print("p {x}\n", .{p.bytes}),
                            .dropped => |x| try w.print("o {t}\n", .{x}),
                        }
                    },
                    'S' => {
                        const m = try std.fmt.hexToBytes(&in, it.next().?);
                        switch (try devs[id].?.send(now, m, &out)) {
                            .queued => {},
                            .dropped => |x| try w.print("o {t}\n", .{x}),
                            .transmit => |t| {
                                try w.writeAll("t ");
                                try wg.config.writeEndpoint(w, t.to);
                                try w.print(" {x}\n", .{t.bytes});
                            },
                        }
                    },
                    'T' => try devs[id].?.tick(now),
                    else => return error.Bad,
                }
                try drain(&devs[id].?, now, w);
                try w.flush();
            },
        }
    }
}
