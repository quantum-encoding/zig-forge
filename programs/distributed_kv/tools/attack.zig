//! attack MODE SECONDS [SEED [THREADS]]
//!
//!   cluster   whole clusters in simulated time, on bad disks and networks (src/sim.zig)
//!   disorder  the same without time: any message at any moment
//!   log       a log cut or damaged anywhere: what is read is what was durable, or nothing at all
//!   liar      a peer that says anything: no crash, and what is committed here stays
//!   bytes     requests, messages and replies made of damaged ones
//!   port      strangers and clients that send anything to a real node, and one that wants to be served
//!
//! Every round has its seed; a fault is printed with it.

const std = @import("std");
const kv = @import("kv");
const lib = kv.lib;
const raft = lib.raft;
const net = lib.net;
const Allocator = std.mem.Allocator;
const Random = std.Random;
const print = std.debug.print;

const Mode = enum { cluster, disorder, log, liar, bytes, port };
var mode: Mode = undefined;
var next: std.atomic.Value(u64) = .init(0);
var bad: std.atomic.Value(u32) = .init(0);
const names = [_][]const u8{ "committed", "operations", "elections", "crashes", "torn", "refused_syncs", "decayed", "events" };
var total: [names.len]std.atomic.Value(u64) = @splat(.init(0));

fn count(comptime name: []const u8, n: u64) void {
    inline for (names, 0..) |x, i| if (comptime std.mem.eql(u8, x, name)) {
        _ = total[i].fetchAdd(n, .monotonic);
    };
}

fn one(gpa: Allocator, seed: u64) !void {
    var prng: Random.DefaultPrng = .init(seed);
    switch (mode) {
        .cluster, .disorder => {
            const r = try if (mode == .cluster) kv.sim.one(gpa, seed) else kv.sim.disorder(gpa, seed);
            inline for (names, 0..) |f, i| _ = total[i].fetchAdd(@field(r, f), .monotonic);
        },
        .log => try logs(gpa, prng.random()),
        .liar => try liar(gpa, prng.random()),
        .bytes => try bytes(gpa, prng.random()),
        .port => unreachable,
    }
}

fn work(end: u64) void {
    // Finds what isn't given back, and refuses what is far too much.
    var checked: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 }) = .init;
    checked.requested_memory_limit = 256 << 20;
    // Clusters are checked for that by the unit tests; here there should be many.
    const gpa = if (mode == .cluster or mode == .disorder) std.heap.c_allocator else checked.allocator();
    while (net.monotonicMs() < end and bad.load(.monotonic) < 10) {
        const seed = next.fetchAdd(1, .monotonic);
        one(gpa, seed) catch |err| {
            print("{t}: seed {d}: {t}\n", .{ mode, seed, err });
            _ = bad.fetchAdd(1, .monotonic);
            continue;
        };
        if (checked.total_requested_bytes != 0) {
            print("{t}: seed {d}: memory is left\n", .{ mode, seed });
            _ = bad.fetchAdd(1, .monotonic);
            return;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.Usage;
    const seconds = try std.fmt.parseInt(u64, args[2], 10);
    const first = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1;
    const threads = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 1;
    if (mode == .port) return port(seconds, first);
    next.store(first, .monotonic);
    const end = net.monotonicMs() + seconds * 1000;
    const list = try init.arena.allocator().alloc(std.Thread, threads);
    for (list) |*t| t.* = try std.Thread.spawn(.{}, work, .{end});
    while (net.monotonicMs() < end and bad.load(.monotonic) < 10) {
        net.pause(@min(30_000, end - net.monotonicMs()));
        status(first);
    }
    for (list) |t| t.join();
    status(first);
    if (bad.load(.monotonic) > 0) std.process.exit(1);
    print("{t}: nothing found\n", .{mode});
}

fn status(first: u64) void {
    print("{t}: from seed {d}, {d} rounds", .{ mode, first, next.load(.monotonic) - first });
    inline for (names, 0..) |f, i| if (total[i].load(.monotonic) > 0) print(", {s} {d}", .{ f, total[i].load(.monotonic) });
    print(", {d} bad\n", .{bad.load(.monotonic)});
}

// ---- a file in memory ----

const Memory = struct {
    gpa: Allocator,
    data: std.ArrayListUnmanaged(u8) = .empty,
    aside_size: u64 = 0,

    fn file(m: *Memory) lib.wal.File {
        return .{ .ctx = m, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
    }
    fn of(ctx: *anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
        const d = of(ctx).data.items;
        if (at + into.len > d.len) return error.EndOfFile;
        @memcpy(into, d[@intCast(at)..][0..into.len]);
    }
    fn write(ctx: *anyopaque, at: u64, b: []const u8) !void {
        const m = of(ctx);
        const from: usize = @intCast(at);
        if (from > m.data.items.len) return error.BehindTheEnd;
        if (from + b.len > m.data.items.len) try m.data.resize(m.gpa, from + b.len);
        @memcpy(m.data.items[from..][0..b.len], b);
    }
    fn sync(_: *anyopaque) !void {}
    fn size(ctx: *anyopaque) !u64 {
        return of(ctx).data.items.len;
    }
    fn cut(ctx: *anyopaque, to: u64) !void {
        of(ctx).data.items.len = @intCast(to);
    }
    fn aside(ctx: *anyopaque, _: u64, n: u64) !void {
        of(ctx).aside_size = n;
    }
};

const State = struct { term: raft.Term = 0, vote: ?raft.NodeId = null, entries: []const raft.Entry = &.{}, end: u64 };

fn same(s: State, r: raft.Raft.Restored) bool {
    if (s.term != r.term or s.vote != r.vote or s.entries.len != r.log.items.len) return false;
    for (s.entries, r.log.items) |a, b| if (a.term != b.term or a.kind != b.kind or !std.mem.eql(u8, a.data, b.data)) return false;
    return true;
}

fn drop(gpa: Allocator, r: *raft.Raft.Restored) void {
    for (r.log.items) |e| gpa.free(e.data);
    r.log.deinit(gpa);
}

fn logs(gpa: Allocator, r: Random) !void {
    var arena_ = std.heap.ArenaAllocator.init(gpa);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var m: Memory = .{ .gpa = gpa };
    defer m.data.deinit(gpa);
    const ids = [_]u64{ 1, 2, 3 };
    var salt: [16]u8 = undefined;
    r.bytes(&salt);
    try lib.wal.Log.create(m.file(), 1, &ids, salt);
    var nothing: raft.Raft.Restored = .{};
    var log = try lib.wal.Log.open(gpa, m.file(), 1, &ids, &nothing);
    defer log.deinit();

    var states: std.ArrayListUnmanaged(State) = .empty;
    try states.append(arena, .{ .end = log.size });
    var now: State = states.items[0];
    const st = log.storage();
    const large = r.uintLessThan(u8, 20) == 0;
    for (0..r.intRangeAtMost(usize, 1, 12)) |_| {
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
            if (r.boolean()) {
                now.term += r.uintLessThan(u64, 3);
                now.vote = if (r.boolean()) r.intRangeAtMost(u64, 1, 3) else null;
                try st.vtable.state(st.ctx, now.term, now.vote);
            } else {
                const keep = r.uintAtMost(usize, now.entries.len);
                const from = if (r.boolean()) now.entries.len else keep;
                var all: std.ArrayListUnmanaged(raft.Entry) = .empty;
                try all.appendSlice(arena, now.entries[0..from]);
                for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                    // Now and then a value made of this very file.
                    const data = if (r.uintLessThan(u8, 6) == 0) try arena.dupe(u8, m.data.items[m.data.items.len -| r.uintLessThan(usize, 5000)..]) else random: {
                        const b = try arena.alloc(u8, r.uintLessThan(usize, if (large) 100_000 else 40));
                        r.bytes(b);
                        break :random b;
                    };
                    try all.append(arena, .{ .term = now.term, .kind = if (r.boolean()) .noop else .command, .data = data });
                }
                now.entries = all.items;
                try st.vtable.append(st.ctx, from + 1, all.items[from..]);
            }
        }
        try st.vtable.sync(st.ctx);
        now.end = log.size;
        try states.append(arena, now);
    }

    const whole = m.data.items.len;
    const whole_copy = try arena.dupe(u8, m.data.items);
    // From here on the bytes may differ.
    var from: usize = whole;
    var to: usize = whole;
    var is_cut = false;
    switch (r.uintLessThan(u8, 5)) {
        0 => {},
        1 => {
            from = r.uintAtMost(usize, whole);
            m.data.items.len = from;
            is_cut = true;
        },
        2 => {
            from = r.uintLessThan(usize, whole);
            m.data.items[from] ^= @as(u8, 1) << r.int(u3);
        },
        3 => {
            const s = states.items[r.uintLessThan(usize, states.items.len)];
            from = @min(whole - 1, @as(usize, @intCast(s.end)) + r.uintLessThan(usize, 24));
            const n = @min(whole - from, r.intRangeAtMost(usize, 1, 64));
            if (r.boolean()) @memset(m.data.items[from..][0..n], 0) else r.bytes(m.data.items[from..][0..n]);
        },
        else => {
            // What a crash leaves behind a whole log.
            const noise = try arena.alloc(u8, r.intRangeAtMost(usize, 1, 200));
            r.bytes(noise);
            // Or a piece of what is there already.
            const at = r.uintLessThan(usize, whole);
            const n = @min(noise.len, whole - at);
            if (r.boolean()) @memcpy(noise[0..n], m.data.items[at..][0..n]);
            try m.data.appendSlice(gpa, noise);
            is_cut = true;
        },
    }
    // Bytes may have been replaced by the same.
    if (!is_cut) {
        from = whole;
        to = 0;
        for (whole_copy, m.data.items, 0..) |x, y, i| if (x != y) {
            from = @min(from, i);
            to = i + 1;
        };
    }
    // The last state that is whole, and whether another whole one is behind the fault.
    var last: usize = 0;
    for (states.items, 0..) |s, i| if (s.end <= from) {
        last = i;
    };
    const behind = !is_cut and from < whole and for (states.items[last + 1 .. states.items.len - 1]) |s| {
        if (s.end >= to) break true;
    } else false;
    var found: raft.Raft.Restored = .{};
    var again = lib.wal.Log.open(gpa, m.file(), 1, &ids, &found) catch |err| switch (err) {
        error.NotALog => return if (from < lib.wal.header_size) {} else error.WholeHeaderRefused,
        // A value may hold a copy of a batch, so damage to several can be told from a crash even with no whole one left.
        error.DamagedLog => return if (behind or (!is_cut and from < states.items[states.items.len - 2].end)) {} else error.GoodLogRefused,
        else => return err,
    };
    defer drop(gpa, &found);
    defer again.deinit();
    if (from < lib.wal.header_size) return error.BadHeaderTaken;
    if (behind) return error.DamageNotSeen;
    if (!same(states.items[last], found)) return error.OtherState;
    // And it goes on.
    const s2 = again.storage();
    try s2.vtable.state(s2.ctx, 77, 1);
    try s2.vtable.sync(s2.ctx);
    var third: raft.Raft.Restored = .{};
    var more = try lib.wal.Log.open(gpa, m.file(), 1, &ids, &third);
    defer drop(gpa, &third);
    defer more.deinit();
    var want = states.items[last];
    want.term = 77;
    want.vote = 1;
    if (!same(want, third)) return error.OtherStateLater;
    count("events", 1);
}

// ---- a peer that lies ----

fn number(r: Random, near: u64) u64 {
    return switch (r.uintLessThan(u8, 12)) {
        0 => std.math.maxInt(u64) - r.uintLessThan(u64, 3),
        1 => r.int(u64),
        2 => 0,
        3 => raft.max_term + 1 - r.uintLessThan(u64, 3),
        4...7 => near,
        else => near +| r.uintLessThan(u64, 4) -| r.uintLessThan(u64, 4),
    };
}

fn liar(gpa: Allocator, r: Random) !void {
    var arena_ = std.heap.ArenaAllocator.init(gpa);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var m: Memory = .{ .gpa = gpa };
    defer m.data.deinit(gpa);
    const ids = [_]u64{ 1, 2, 3 };
    try lib.wal.Log.create(m.file(), 1, &ids, @splat(1));
    var nothing: raft.Raft.Restored = .{};
    var log = try lib.wal.Log.open(gpa, m.file(), 1, &ids, &nothing);
    defer log.deinit();
    const Sink = struct {
        n: u64 = 0,
        fn send(ctx: *anyopaque, _: raft.Message) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.n += 1;
        }
        fn reply(_: *anyopaque, _: u64, _: lib.replica.Reply) void {}
    };
    var sink: Sink = .{};
    var n = try lib.replica.Replica.init(gpa, .{ .id = 1, .nodes = &ids, .seed = r.int(u64), .max_log_bytes = 100_000 }, log.storage(), .{}, 0);
    defer n.deinit();
    var now: u64 = 0;
    var kept: std.ArrayListUnmanaged(raft.Entry) = .empty;
    var fatal = false;
    for (0..r.intRangeAtMost(usize, 20, 300)) |_| {
        count("events", 1);
        const x = &n.raft;
        switch (r.uintLessThan(u8, 10)) {
            0 => {
                now += r.uintLessThan(u64, 1500);
                try x.tick(now);
            },
            1 => {
                var buf: [60]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                const q: lib.kv.Request = .{ .op = switch (r.uintLessThan(u8, 3)) {
                    0 => .open,
                    1 => .{ .get = .{ .key = "a" } },
                    else => .{ .list = .{ .limit = 3, .prefix = "" } },
                } };
                try q.encode(&w);
                try n.request(1, w.buffered(), r.int(u64), .{ .ctx = &sink, .reply = Sink.reply });
            },
            else => {
                const term = number(r, x.term);
                const index = number(r, if (r.boolean()) x.lastIndex() else x.commit);
                const at = @min(index, x.lastIndex());
                const prev_term = if (r.boolean() and at > 0) x.log.items[@intCast(at - 1)].term else number(r, x.term);
                const entries = try arena.alloc(raft.Entry, r.uintLessThan(usize, 5));
                var t = @max(prev_term, 1);
                for (entries) |*e| {
                    if (r.uintLessThan(u8, 5) == 0) t = number(r, term);
                    var data: std.Io.Writer.Allocating = .init(arena);
                    try data.writer.writeInt(u64, r.int(u64), .little);
                    try (lib.kv.Request{ .session = r.uintLessThan(u64, 9), .number = r.uintLessThan(u64, 5), .op = .{ .set = .{ .key = "a", .ttl_ms = number(r, 5), .value = "v" } } }).encode(&data.writer);
                    // Now and then what isn't a request.
                    e.* = .{ .term = t, .kind = if (r.boolean()) .noop else .command, .data = if (r.uintLessThan(u8, 100) == 0) "?" else data.written() };
                }
                const body: raft.Message.Body = switch (r.uintLessThan(u8, 8)) {
                    0 => .{ .vote = .{ .last_index = index, .last_term = prev_term, .pre = r.boolean() } },
                    1, 2 => .{ .vote_answer = .{ .granted = r.uintLessThan(u8, 4) > 0, .pre = r.boolean() } },
                    3, 4 => .{ .append_answer = .{ .ok = r.boolean(), .match = index, .round = number(r, x.round) } },
                    else => .{ .append = .{ .prev_index = index, .prev_term = prev_term, .commit = number(r, x.lastIndex()), .round = number(r, 5), .entries = entries } },
                };
                try x.step(.{ .from = if (r.uintLessThan(u8, 30) == 0) number(r, 2) else r.intRangeAtMost(u64, 2, 3), .to = 1, .term = if (body == .vote_answer and r.boolean()) x.term +| 1 else term, .body = body });
            },
        }
        if (r.uintLessThan(u8, 4) > 0) n.flush(.{ .ctx = &sink, .send = Sink.send }, .{ .ctx = &sink, .reply = Sink.reply }) catch |err| {
            // An entry that is no request: this node stops rather than pass over it.
            if (err != error.Invalid) return err;
            fatal = true;
        };
        if (x.commit > x.lastIndex() or x.applied > x.commit) return error.CommittedWithoutEntry;
        if (x.commit < kept.items.len) return error.CommitWentBack;
        for (kept.items, x.log.items[0..kept.items.len]) |a, b| if (a.term != b.term or !std.mem.eql(u8, a.data, b.data)) return error.CommittedChanged;
        for (x.log.items[kept.items.len..@intCast(x.commit)]) |e| try kept.append(arena, .{ .term = e.term, .kind = e.kind, .data = try arena.dupe(u8, e.data) });
        if (fatal) break;
    }
    // What it took in last isn't on the disk yet.
    try n.raft.flush(.{ .ctx = &sink, .send = Sink.send });
    // The file has what the node believes to have.
    var found: raft.Raft.Restored = .{};
    var again = try lib.wal.Log.open(gpa, m.file(), 1, &ids, &found);
    defer drop(gpa, &found);
    defer again.deinit();
    if (!same(.{ .term = n.raft.term, .vote = n.raft.vote, .entries = n.raft.log.items, .end = 0 }, found)) return error.FileDiffers;
}

// ---- bytes ----

fn damage(r: Random, b: []u8) []u8 {
    var len = b.len;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        if (len == 0) break;
        switch (r.uintLessThan(u8, 4)) {
            0 => len = r.uintLessThan(usize, len),
            1 => b[r.uintLessThan(usize, len)] = ([_]u8{ 0, 0xff, 0x7f, 0x80 })[r.uintLessThan(usize, 4)],
            2 => b[r.uintLessThan(usize, len)] = r.int(u8),
            else => b[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3),
        }
    }
    return b[0..len];
}

fn someRequest(r: Random) lib.kv.Request {
    const keys = [_][]const u8{ "a", "ab", "b", "b/1", "\x00", "a long key of some forty letters or so" };
    const key = keys[r.uintLessThan(usize, keys.len)];
    return .{ .session = r.uintLessThan(u64, 4), .number = number(r, 3), .op = switch (r.uintLessThan(u8, 7)) {
        0 => .open,
        1, 2 => .{ .set = .{ .ttl_ms = number(r, 9), .key = key, .value = keys[r.uintLessThan(usize, keys.len)] } },
        3 => .{ .delete = .{ .key = key } },
        4 => .{ .cas = .{ .version = number(r, 5), .ttl_ms = number(r, 9), .key = key, .value = "v" } },
        5 => .{ .get = .{ .key = key } },
        else => .{ .list = .{ .limit = @truncate(number(r, 9)), .prefix = key[0..r.uintAtMost(usize, 1)], .after = key } },
    } };
}

fn bytes(gpa: Allocator, r: Random) !void {
    var arena_ = std.heap.ArenaAllocator.init(gpa);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var store: lib.kv.Store = .init(gpa, r.int(u64));
    defer store.deinit();
    var index: u64 = 0;
    for (0..100) |_| {
        count("events", 1);
        var w: std.Io.Writer.Allocating = .init(arena);
        try w.writer.writeInt(u64, number(r, 100), .little);
        try someRequest(r).encode(&w.writer);
        const b = if (r.boolean()) damage(r, w.written()) else w.written();
        if (b.len >= 8) {
            if (lib.kv.Request.decode(b[8..])) |q| {
                // What is read is what was written, to the byte.
                var again: std.Io.Writer.Allocating = .init(arena);
                try q.encode(&again.writer);
                if (!std.mem.eql(u8, again.written(), b[8..])) return error.TwoWaysToSayIt;
            } else |_| {}
        }
        index += 1;
        _ = store.apply(index, b) catch |err| if (err != error.Invalid) return err;
        var keys: usize = 0;
        var it = store.keys.inorderIterator();
        var last: []const u8 = "";
        while (it.next()) |k| : (keys += 1) {
            if (!std.mem.lessThan(u8, last, k.key)) return error.NotInOrder;
            last = k.key;
        }
        if (keys != store.count) return error.OtherCount;

        var a: std.Io.Writer.Allocating = .init(arena);
        const entries = [_]raft.Entry{ .{ .term = 1, .kind = .noop, .data = "" }, .{ .term = 2, .kind = .command, .data = b } };
        try lib.wire.encode(.{ .from = 1, .to = 2, .term = 3, .body = switch (r.uintLessThan(u8, 3)) {
            0 => .{ .vote = .{ .last_index = 1, .last_term = 1, .pre = true } },
            1 => .{ .append_answer = .{ .ok = true, .match = 1, .round = 1 } },
            else => .{ .append = .{ .prev_index = 1, .prev_term = 1, .commit = 1, .round = 1, .entries = &entries } },
        } }, &a.writer);
        const c = damage(r, a.written());
        if (lib.wire.decode(arena, c)) |m| {
            var again: std.Io.Writer.Allocating = .init(arena);
            try lib.wire.encode(m, &again.writer);
            if (!std.mem.eql(u8, again.written(), c)) return error.TwoWaysToSayIt;
        } else |_| {}
        if (lib.wire.decodeReply(c)) |reply| {
            var list: lib.wire.Keys = .init(if (reply.body == .keys) reply.body.keys else "");
            while (list.next() catch null) |_| {}
        } else |_| {}
    }
}

// ---- the port ----

const client_key: lib.Key = @splat(9);

fn runNode(n: *lib.Node) void {
    n.run() catch |err| std.debug.panic("the node ended: {t}", .{err});
}

fn port(seconds: u64, seed: u64) !void {
    const gpa = std.heap.c_allocator;
    var prng: Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var path: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&path, "/tmp/kv-attack-{x}", .{net.random(8)}, 0);
    const n = try lib.Node.create(gpa, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{}, .data_dir = dir, .create = true, .client_key = client_key, .peer_key = @as(lib.Key, @splat(8)) });
    const t = try std.Thread.spawn(.{}, runNode, .{n});
    const end = net.monotonicMs() + seconds * 1000;
    var honest = try lib.Client.init(gpa, &.{n.address}, .{ .key = client_key, .timeout_ms = 5000 });
    defer honest.deinit();
    const Bad = struct { fd: std.c.fd_t, channel: ?lib.secure.Channel };
    var conns: std.ArrayListUnmanaged(Bad) = .empty;
    var word: u64 = 0;
    var slowest: u64 = 0;
    var served: u64 = 0;
    var next_word = net.monotonicMs();
    while (net.monotonicMs() < end) {
        if (conns.items.len < 150) {
            const fd = net.connect(n.address) orelse continue;
            var b: Bad = .{ .fd = fd, .channel = null };
            const secret: lib.secure.Secret = try .from(net.random(32));
            var hello = (lib.secure.Hello{ .role = if (r.boolean()) .client else .peer, .id = r.uintLessThan(u64, 3), .public = secret.public }).bytes();
            switch (r.uintLessThan(u8, 4)) {
                0 => _ = damage(r, &hello),
                1 => {},
                else => {
                    hello = (lib.secure.Hello{ .role = .client, .id = 0, .public = secret.public }).bytes();
                    _ = net.write(fd, &hello) catch null;
                    var theirs: [lib.secure.hello_size]u8 = undefined;
                    var have: usize = 0;
                    while (have < theirs.len and net.wait(fd, false, 2000)) have += (net.read(fd, theirs[have..]) catch break) orelse 0;
                    if (have == theirs.len) b.channel = try .init(client_key, secret, &hello, &theirs, true);
                },
            }
            if (b.channel == null) _ = net.write(fd, hello[0..r.uintAtMost(usize, hello.len)]) catch null;
            try conns.append(gpa, b);
        }
        for (0..20) |_| {
            const i = r.uintLessThan(usize, conns.items.len);
            const b = &conns.items[i];
            var arena_ = std.heap.ArenaAllocator.init(gpa);
            defer arena_.deinit();
            var gone = r.uintLessThan(u8, 40) == 0;
            if (b.channel) |*ch| {
                var out: std.ArrayListUnmanaged(u8) = .empty;
                defer out.deinit(gpa);
                for (0..r.uintLessThan(usize, 200)) |_| {
                    var w: std.Io.Writer.Allocating = .init(arena_.allocator());
                    try w.writer.writeInt(u64, r.int(u64), .little);
                    var q = someRequest(r);
                    // Not the session of the honest one.
                    q.session ^= 0xaaaaaaaaaaaaaaaa;
                    try q.encode(&w.writer);
                    try ch.seal(gpa, &out, &.{if (r.uintLessThan(u8, 5) == 0) damage(r, w.written()) else w.written()});
                }
                const bytes_ = if (r.uintLessThan(u8, 20) == 0) damage(r, out.items) else out.items;
                const sent = net.write(b.fd, bytes_) catch null;
                gone = gone or sent != bytes_.len;
                // Half of them never read.
                if (i % 2 == 0) {
                    var in: [64 * 1024]u8 = undefined;
                    _ = net.read(b.fd, &in) catch null;
                }
            } else {
                var noise: [300]u8 = undefined;
                r.bytes(&noise);
                gone = gone or (net.write(b.fd, noise[0..r.uintLessThan(usize, noise.len)]) catch null) == null;
            }
            if (gone) {
                _ = std.c.close(b.fd);
                _ = conns.swapRemove(i);
            }
            if (conns.items.len == 0) break;
        }
        word += 1;
        const began = net.monotonicMs();
        var text: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&text, "{d}", .{word});
        _ = honest.set("honest", value, 0) catch |err| switch (err) {
            error.LogFull => {},
            // Ten thousand sessions of others came since.
            error.SessionLost => continue,
            else => return err,
        };
        const got = (try honest.get("honest")) orelse return error.Lost;
        defer got.deinit(gpa);
        if (n.replica.raft.log_bytes < 200 << 20 and !std.mem.eql(u8, got.value, value)) return error.OtherValue;
        slowest = @max(slowest, net.monotonicMs() - began);
        served += 1;
        if (net.monotonicMs() > next_word) {
            print("port: seed {d}, served {d}, slowest {d} ms, log {d} MiB\n", .{ seed, served, slowest, n.replica.raft.log_bytes >> 20 });
            next_word += 30_000;
        }
    }
    n.stop();
    t.join();
    n.destroy();
    print("port: seed {d}, served {d}, slowest {d} ms: nothing found\n", .{ seed, served, slowest });
}
