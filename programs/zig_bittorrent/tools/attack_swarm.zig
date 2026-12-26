//! An honest seed and an honest peer that wants the torrent, and up to twelve others that say
//! anything, as fast as they like, and read what they please.
//!
//!     attack-swarm SECONDS SEED [ROUND]
//!
//! After each step: no more peers are being served than there are slots, as those peers see it, and
//! memory stays below a bound. In the end the honest peer has the torrent, however long it took;
//! nothing wrong was stored, and nothing that was not checked was read.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Counter = @import("counter.zig").Counter;
const wire = bt.wire;
const Swarm = bt.swarm.Swarm;
const PeerId = bt.swarm.PeerId;
const Bits = std.DynamicBitSetUnmanaged;

const slots = 3;
const memory = 24 << 20;

const Node = struct {
    swarm: Swarm,
    counter: Counter,
    data: []const u8,
    store: []u8,
    complete: bool = false,

    fn read(ctx: *anyopaque, piece: u32, begin: u32, out: []u8) error{StorageFailed}!void {
        const n: *Node = @ptrCast(@alignCast(ctx));
        if (!n.swarm.have.isSet(piece)) @panic("a piece was read that has not been checked");
        @memcpy(out, n.store[@as(usize, piece) * n.swarm.m.?.piece_length + begin ..][0..out.len]);
    }
    fn write(ctx: *anyopaque, piece: u32, data: []const u8) error{StorageFailed}!void {
        const n: *Node = @ptrCast(@alignCast(ctx));
        const at = @as(usize, piece) * n.swarm.m.?.piece_length;
        if (!std.mem.eql(u8, data, n.data[at..][0..data.len])) @panic("something wrong was stored");
        @memcpy(n.store[at..][0..data.len], data);
    }
    fn start(n: *Node, a: std.mem.Allocator, full: bool, now: u64) !void {
        const count = n.swarm.m.?.piece_count;
        var have: Bits = if (full) try .initFull(a, count) else try .initEmpty(a, count);
        try n.swarm.start(.{ .ctx = n, .readFn = read, .writeFn = write }, &have, now);
    }
};

const Hostile = struct {
    node: *Node,
    id: PeerId,
    v2: bool,
    /// Of what it has not read, this much was looked at.
    seen: usize = 0,
    in: std.ArrayList(u8) = .empty,
    shaken: bool = false,
    unchoked: bool = false,
    reads: bool,
    fast: bool,
    extensions: bool,
    /// Breaks no rule, and so stays for long.
    careful: bool,
    asked: std.ArrayList(wire.Block) = .empty,
    hashes: std.ArrayList(wire.HashRange) = .empty,
    gone: bool = false,

    /// What it is told, whether it is read or not.
    fn listen(h: *Hostile, a: std.mem.Allocator) !void {
        const out = h.node.swarm.output(h.id);
        try h.in.appendSlice(a, out[h.seen..]);
        h.seen = out.len;
        var used: usize = 0;
        if (!h.shaken) {
            if (h.in.items.len < wire.handshake_length) return;
            h.shaken = true;
            used = wire.handshake_length;
        }
        while (try wire.decode(h.in.items[used..], 1 << 24)) |d| : (used += d.len) switch (d.message) {
            .unchoke => h.unchoked = true,
            .choke => h.unchoked = false,
            .request => |b| if (h.asked.items.len < 64) try h.asked.append(a, b),
            .hash_request => |r| if (h.hashes.items.len < 8) try h.hashes.append(a, r),
            else => {},
        };
        const rest = h.in.items[used..];
        std.mem.copyForwards(u8, h.in.items, rest);
        h.in.shrinkRetainingCapacity(rest.len);
    }
};

const World = struct {
    a: std.mem.Allocator,
    r: std.Random,
    now: u64 = 1000,
    text: std.ArrayList(u8) = .empty,

    fn any(w: *World, h: *Hostile) !wire.Message {
        const r = w.r;
        const m = h.node.swarm.m;
        const pieces: u32 = if (m) |*x| x.piece_count else 9;
        const piece = r.uintLessThan(u32, pieces);
        const length: u32 = if (m) |*x| x.pieceLength(piece) else 16384;
        const begin = r.uintLessThan(u32, (length + 16383) / 16384) * 16384;
        const block: wire.Block = .{ .piece = piece, .begin = begin, .length = @min(16384, length - begin) };
        return switch (r.uintLessThan(u8, 28)) {
            0 => .keep_alive,
            1 => .choke,
            2, 3 => .unchoke,
            4, 5, 6 => .interested,
            7 => .not_interested,
            8, 9 => .{ .have = piece },
            10, 11, 12 => .{ .request = block },
            13 => .{ .cancel = block },
            14 => .{ .port = r.int(u16) },
            15 => .{ .suggest = piece },
            16 => .{ .allowed_fast = piece },
            // The one asked for, right or wrong, or refused.
            17, 18, 19, 20 => blk: {
                if (h.asked.items.len == 0) break :blk .keep_alive;
                const b = h.asked.orderedRemove(r.uintLessThan(usize, h.asked.items.len));
                if (h.fast and r.uintLessThan(u8, 3) == 0) break :blk .{ .reject = b };
                const at = @as(usize, b.piece) * h.node.swarm.m.?.piece_length + b.begin;
                const data = try w.a.dupe(u8, h.node.data[at..][0..b.length]);
                if (!h.careful and r.boolean()) data[r.uintLessThan(usize, data.len)] ^= 1;
                break :blk .{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data } };
            },
            21, 22 => blk: {
                if (h.hashes.items.len == 0) break :blk .keep_alive;
                const q = h.hashes.orderedRemove(0);
                if (h.careful or r.boolean()) break :blk .{ .hash_reject = q };
                const list = try w.a.alloc(u8, @as(usize, q.length + q.uncles()) * 32);
                r.bytes(list);
                break :blk .{ .hashes = .{ .range = q, .hashes = list } };
            },
            23, 24 => blk: {
                const x = m orelse break :blk .keep_alive;
                const f = &x.files[r.uintLessThan(usize, x.files.len)];
                break :blk .{ .hash_request = .{ .root = f.root orelse @splat(0), .base = r.uintLessThan(u32, 3), .index = r.uintLessThan(u32, 4) * 2, .length = 2, .proof_layers = r.uintLessThan(u32, 5) } };
            },
            else => .{ .extended = .{ .id = r.uintLessThan(u8, 3), .payload = switch (r.uintLessThan(u8, 8)) {
                0 => "d1:md11:ut_metadatai1e6:ut_pexi2ee4:reqqi500ee",
                1 => "d1:md11:ut_metadatai0e6:ut_pexi0eee",
                2 => "d13:metadata_sizei700ee",
                3 => "d8:msg_typei0e5:piecei0ee",
                4 => "d8:msg_typei2e5:piecei0ee",
                5 => "d8:msg_typei1e5:piecei0e10:total_sizei5eeabcde",
                6 => "d5:added6:\x08\x08\x08\x08\x1a\xe17:added.f1:\x00e",
                else => "de",
            } } },
        };
    }

    fn next(w: *World, h: *Hostile) !wire.Message {
        const m = try w.any(h);
        if (!h.careful) return m;
        const fine = switch (m) {
            .suggest, .allowed_fast => h.fast,
            .hash_request => h.v2,
            .extended => |x| h.extensions and x.id < 2,
            // Before it has the metadata nothing has a number.
            .request, .cancel => h.node.swarm.storage != null,
            else => true,
        };
        return if (fine) m else .keep_alive;
    }

    fn say(w: *World, h: *Hostile) !void {
        w.text.clearRetainingCapacity();
        // Often one and the same exchange, again and again.
        const n = 1 + w.r.uintLessThan(usize, 6);
        const times: usize = if (w.r.uintLessThan(u8, 6) == 0) w.r.uintLessThan(usize, 4000) else 1;
        var list: [6]wire.Message = undefined;
        for (list[0..n]) |*m| m.* = try w.next(h);
        // Requests taken back do not count against how many it may make.
        if (h.careful and times > 1) for (list[0..n], 0..) |*m, i| {
            m.* = switch (m.*) {
                .request => |b| if (i + 1 < n) .{ .request = b } else .interested,
                .piece, .reject, .hashes, .hash_reject, .hash_request, .extended => .keep_alive,
                else => m.*,
            };
            if (i > 0 and list[i - 1] == .request) m.* = .{ .cancel = list[i - 1].request };
        };
        for (0..times) |_| for (list[0..n]) |m| {
            const x = wire.encode(m);
            try w.text.appendSlice(w.a, x.slice());
            switch (m) {
                .piece => |p| try w.text.appendSlice(w.a, p.data),
                .extended => |p| try w.text.appendSlice(w.a, p.payload),
                .hashes => |p| try w.text.appendSlice(w.a, p.hashes),
                else => {},
            }
        };
        if (!h.careful and w.r.uintLessThan(u32, 200) == 0) w.text.items[w.r.uintLessThan(usize, w.text.items.len)] ^= @as(u8, 1) << w.r.int(u3);
        try h.node.swarm.receive(h.id, w.text.items, w.now);
    }
};

var worst_wait: u64 = 0;
var worst_memory: usize = 0;

fn round(gpa: std.mem.Allocator, seed: u64, loud: bool) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = .{ .a = a, .r = r };

    // The torrent.
    const format = r.enumValue(bt.create.Format);
    const piece_length = @as(u32, 16384) << r.uintLessThan(u5, 3);
    const inputs = try a.alloc(bt.create.Input, 1 + r.uintLessThan(usize, 4));
    for (inputs, 0..) |*x, i| x.* = .{ .path = try std.fmt.allocPrint(a, "f{d}", .{i}), .length = if (r.uintLessThan(u8, 6) == 0) r.uintLessThan(u64, 3) else r.uintLessThan(u64, 300_000) };
    inputs[0].length += 1;
    var c = try bt.create.Creator.init(a, inputs, .{ .name = "t", .format = format, .piece_length = piece_length, .private = r.uintLessThan(u8, 5) == 0 });
    const contents = try a.alloc([]u8, inputs.len);
    for (inputs, contents) |x, *d| {
        d.* = try a.alloc(u8, @intCast(x.length));
        r.bytes(d.*);
        try c.write(d.*);
        try c.endFile();
    }
    var tw: std.Io.Writer.Allocating = .init(a);
    try c.finish(&tw.writer);
    const m = try bt.metainfo.parse(a, tw.written());
    const data = try a.alloc(u8, @as(usize, m.piece_count) * m.piece_length);
    @memset(data, 0);
    for (m.files) |*f| if (!f.padding) {
        const name = f.path[f.path.len - 1] - '0';
        @memcpy(data[@intCast(f.offset)..][0..@intCast(f.length)], contents[name]);
    };

    var nodes: [2]Node = undefined;
    const magnet = r.uintLessThan(u8, 3) == 0;
    for (&nodes, 0..) |*n, i| {
        n.* = .{ .swarm = undefined, .counter = .{ .under = gpa }, .data = data, .store = try a.alloc(u8, data.len) };
        if (i == 0) @memcpy(n.store, data) else @memset(n.store, 0);
        const o: bt.swarm.Options = .{ .peer_id = @splat(@intCast('A' + i)), .max_peers = 16, .upload_slots = slots, .piece_memory = 1 << 20, .listen_port = 7000, .dht_port = 9 };
        n.swarm = try .init(n.counter.allocator(), if (i == 1 and magnet) .{ .hashes = .{ .v1 = m.v1, .v2 = m.v2 } } else .{ .metainfo = m }, o, r);
        if (i == 0 or !magnet) try n.start(a, i == 0, w.now);
    }
    defer for (&nodes) |*n| n.swarm.deinit();

    var link: ?[2]PeerId = null;
    var hostile: [12]Hostile = undefined;
    var count: usize = 0;
    // Later there are fewer new ones: whoever delivered wrong data alone is not let in again.
    var budget: usize = 40;
    const begin = w.now;
    var busy: usize = 0;
    while (!nodes[1].complete or busy < 300) : (busy += 1) {
        // The honest ones find each other again.
        if (link == null) link = .{
            nodes[0].swarm.add(false, .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 2 }, .port = 999 } }, w.now) catch continue,
            nodes[1].swarm.add(true, .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = 7000 } }, w.now) catch return error.NoRoom,
        };
        for (0..2) |side| {
            const from = &nodes[side].swarm;
            const out = from.output(link.?[side]);
            const n = @min(out.len, r.uintLessThan(usize, 60_000));
            if (n == 0) continue;
            const bytes = try gpa.dupe(u8, out[0..n]);
            defer gpa.free(bytes);
            try from.sent(link.?[side], n, w.now);
            try nodes[1 - side].swarm.receive(link.?[1 - side], bytes, w.now);
        }
        if (count < hostile.len and budget > 0 and r.uintLessThan(u8, 4) == 0) join: {
            const n = &nodes[r.uintLessThan(usize, 2)];
            const id = n.swarm.add(r.boolean(), if (r.boolean()) .{ .ip4 = .{ .bytes = .{ 10, 0, 1, @intCast(count) }, .port = 7 } } else null, w.now) catch break :join;
            budget -= 1;
            const v2 = m.v2 != null and (m.v1 == null or r.boolean());
            var name: [20]u8 = undefined;
            r.bytes(&name);
            const h: wire.Handshake = .{ .reserved = .{ .fast = r.uintLessThan(u8, 4) != 0, .extensions = r.boolean(), .dht = r.boolean(), .v2 = r.boolean() }, .hash = if (v2) m.v2.?[0..20].* else m.v1.?, .peer_id = name };
            hostile[count] = .{ .node = n, .id = id, .v2 = v2, .fast = h.reserved.fast, .extensions = h.reserved.extensions, .reads = r.uintLessThan(u8, 3) != 0, .careful = r.uintLessThan(u8, 3) != 0 };
            count += 1;
            try n.swarm.receive(id, &h.encode(), w.now);
            const first: wire.Message = if (h.reserved.fast) (if (r.uintLessThan(u8, 4) != 0) .have_all else .have_none) else .interested;
            try n.swarm.receive(id, wire.encode(first).slice(), w.now);
        }
        for (hostile[0..count]) |*h| {
            for (0..r.uintLessThan(usize, 4)) |_| try w.say(h);
            try h.listen(a);
            if (h.reads) {
                const n = h.node.swarm.output(h.id).len;
                try h.node.swarm.sent(h.id, n, w.now);
                h.seen = 0;
            }
        }
        for (&nodes, 0..) |*n, i| {
            try n.swarm.tick(w.now);
            while (n.swarm.nextEvent()) |e| switch (e) {
                .metadata => try n.start(a, false, w.now),
                .complete => n.complete = true,
                .failed => return error.Failed,
                .close => |x| {
                    try n.swarm.remove(x.peer, w.now);
                    if (link != null and link.?[i] == x.peer) {
                        // What a wrong name or a rule broken would do to an honest pair.
                        if (x.reason != .timeout and x.reason != .upgrade and x.reason != .disconnected) {
                            std.debug.print("{t}\n", .{x.reason});
                            return error.HonestPeerLeft;
                        }
                        try nodes[1 - i].swarm.remove(link.?[1 - i], w.now);
                        link = null;
                    }
                    for (hostile[0..count]) |*h| if (h.node == n and h.id == x.peer) {
                        h.gone = true;
                    };
                },
                else => {},
            };
            if (n.counter.held > memory) {
                std.debug.print("{d} octets held\n", .{n.counter.held});
                return error.TooMuchMemory;
            }
            worst_memory = @max(worst_memory, n.counter.held);
        }
        var i: usize = 0;
        while (i < count) if (hostile[i].gone) {
            count -= 1;
            hostile[i] = hostile[count];
        } else {
            i += 1;
        };
        for (&nodes) |*n| {
            var served: usize = 0;
            for (hostile[0..count]) |*h| if (h.node == n) {
                try h.listen(a);
                served += @intFromBool(h.unchoked);
            };
            if (served > slots) {
                std.debug.print("{d} are served\n", .{served});
                return error.TooManyServed;
            }
        }
        w.now += r.uintLessThan(u64, 1500);
        if (w.now - begin > 6 * 3600 * 1000) {
            if (loud) std.debug.print("have {d} of {d}\n", .{ nodes[1].swarm.have_count, m.piece_count });
            return error.NeverDone;
        }
        if (!nodes[1].complete) worst_wait = @max(worst_wait, w.now - begin);
    }
}

fn seconds() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const end = seconds() + try std.fmt.parseInt(u64, args[1], 10);
    const base = try std.fmt.parseInt(u64, args[2], 10) << 32;
    if (args.len > 3) return round(init.gpa, base + try std.fmt.parseInt(u64, args[3], 10), true);
    var n: u64 = 0;
    while (seconds() < end) : (n += 1) round(init.gpa, base + n, false) catch |e| {
        std.debug.print("round {d}: {t}\n", .{ n, e });
        return e;
    };
    std.debug.print("{d} rounds; the longest took {d} s of their time; {d} KiB held at most\n", .{ n, worst_wait / 1000, worst_memory >> 10 });
}
