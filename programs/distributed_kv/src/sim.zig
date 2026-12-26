//! Whole clusters in one thread, with time, network and disks made of numbers from a seed.
//!
//! Messages are lost, doubled, late and out of order; nodes are cut off and crash, also in the middle of a write,
//! and then of the sectors not yet durable any may be there; clocks differ. The clients note what they asked, when,
//! and what they were told. Checked is:
//!   - a term has one leader, and what is committed anywhere is the same everywhere and for ever;
//!   - every answer is the one that a simple model gives that carries out the committed entries one by one;
//!   - what began after another request had ended comes after it (with the former: linearizable);
//!   - no request is carried out twice, no node refuses its log after a crash;
//!   - when all is well again, all requests get their answers and all nodes come to hold the same.

const std = @import("std");
const raft = @import("raft.zig");
const wal = @import("wal.zig");
const kv = @import("kv.zig");
const wire = @import("wire.zig");
const replica = @import("replica.zig");
const Allocator = std.mem.Allocator;
const Random = std.Random;

/// A file as the disk has it, and as the system shows it.
const Disk = struct {
    gpa: Allocator,
    random: Random,
    shown: std.ArrayListUnmanaged(u8) = .empty,
    durable: std.ArrayListUnmanaged(u8) = .empty,
    /// What a sync will write. Shown bytes outside may be on the disk or not: after a sync that failed the system
    /// takes them for written.
    dirty: struct { from: usize = 0, to: usize = 0 } = .{},
    /// The node ends at one of its next writes or syncs.
    crash_in: ?u32 = null,
    sector: usize,
    failures: usize = 0,
    last_write: usize = 0,

    fn file(d: *Disk) wal.File {
        return .{ .ctx = d, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
    }
    fn of(ctx: *anyopaque) *Disk {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
        const d = of(ctx);
        if (at + into.len > d.shown.items.len) return error.EndOfFile;
        @memcpy(into, d.shown.items[@intCast(at)..][0..into.len]);
    }
    fn write(ctx: *anyopaque, at: u64, bytes: []const u8) !void {
        const d = of(ctx);
        const from: usize = @intCast(at);
        if (from > d.shown.items.len) return error.BehindTheEnd;
        if (d.ends()) {
            // A full disk takes a part.
            try d.put(from, bytes[0..d.random.uintAtMost(usize, bytes.len)]);
            return error.Crash;
        }
        try d.put(from, bytes);
        d.last_write = from;
    }
    fn put(d: *Disk, from: usize, bytes: []const u8) !void {
        const end = from + bytes.len;
        if (end > d.shown.items.len) try d.shown.resize(d.gpa, end);
        @memcpy(d.shown.items[from..end], bytes);
        d.dirty = if (d.dirty.from == d.dirty.to) .{ .from = from, .to = end } else .{ .from = @min(from, d.dirty.from), .to = @max(end, d.dirty.to) };
    }
    fn ends(d: *Disk) bool {
        const n = d.crash_in orelse return false;
        d.crash_in = n -| 1;
        return n == 0;
    }
    fn sync(ctx: *anyopaque) !void {
        const d = of(ctx);
        if (d.ends()) {
            switch (d.random.uintLessThan(u8, 3)) {
                0 => {},
                1 => try d.settle(),
                else => {
                    // The disk refuses some, and the system forgets that there was something to write.
                    d.failures += 1;
                    try d.some(d.shown.items.len);
                    d.dirty = .{};
                },
            }
            return error.Crash;
        }
        try d.settle();
    }
    fn settle(d: *Disk) !void {
        try d.length(d.shown.items.len);
        @memcpy(d.durable.items[d.dirty.from..d.dirty.to], d.shown.items[d.dirty.from..d.dirty.to]);
        d.dirty = .{};
    }
    fn length(d: *Disk, to: usize) !void {
        const was = d.durable.items.len;
        try d.durable.resize(d.gpa, to);
        if (to > was) @memset(d.durable.items[was..], 0);
    }
    /// The file gets this length, and of the sectors that wait any may be written.
    fn some(d: *Disk, to: usize) !void {
        try d.length(to);
        const all = d.random.boolean();
        var at = d.dirty.from;
        const stop = @min(d.dirty.to, to);
        while (at < stop) {
            const end = @min((at / d.sector + 1) * d.sector, stop);
            if (all or d.random.uintLessThan(u8, 3) > 0) @memcpy(d.durable.items[at..end], d.shown.items[at..end]);
            at = end;
        }
    }
    fn size(ctx: *anyopaque) !u64 {
        return of(ctx).shown.items.len;
    }
    fn cut(ctx: *anyopaque, to: u64) !void {
        const d = of(ctx);
        if (d.ends()) return error.Crash;
        d.shown.items.len = @intCast(to);
        d.dirty.to = @min(d.dirty.to, d.shown.items.len);
        if (d.dirty.from >= d.dirty.to) d.dirty = .{};
    }
    fn aside(ctx: *anyopaque, _: u64, _: u64) !void {
        if (of(ctx).ends()) return error.Crash;
    }

    /// Only the program ends, or the whole machine.
    fn crash(d: *Disk) !void {
        d.crash_in = null;
        if (d.random.boolean()) return;
        // Of a file that was cut and not yet synced either length may be there: the longer is the harder case.
        const both = @min(d.durable.items.len, d.shown.items.len);
        const more = d.random.uintAtMost(usize, d.shown.items.len - both);
        const kept = d.durable.items.len;
        if (more > 0 or d.dirty.from < d.dirty.to) try d.some(@max(kept, both + more));
        d.dirty = .{};
        d.shown.clearRetainingCapacity();
        try d.shown.appendSlice(d.gpa, d.durable.items);
    }
    fn deinit(d: *Disk) void {
        d.shown.deinit(d.gpa);
        d.durable.deinit(d.gpa);
    }
};

const Node = struct {
    sim: *Sim,
    id: raft.NodeId,
    disk: Disk,
    log: wal.Log = undefined,
    replica: replica.Replica = undefined,
    up: bool = false,
    /// Its clocks: how fast, in thousandths, and how wrong.
    rate: u64,
    wall_offset: u64,
    side: u8 = 0,
    /// It stands still until then, and finds everything waiting.
    asleep: u64 = 0,
    seen_commit: raft.Index = 0,
    wakes: u64 = 0,

    fn clock(n: *const Node) u64 {
        return n.sim.now * n.rate / 1000;
    }
    fn wall(n: *const Node) u64 {
        return epoch + n.sim.now +% n.wall_offset;
    }
};
const epoch = 1_800_000_000_000;

const keys = [_][]const u8{ "a", "b", "ab", "b/1", "b/2" };

const Op = struct {
    client: usize,
    session: u64,
    number: u64,
    request: kv.Request,
    value: [8]u8 = undefined,
    began: u64,
    ended: u64 = 0,
    /// The answer says that it was not and won't be carried out.
    refused: bool = false,
    reply: replica.Reply = .{ .status = .unknown },
    got: []const u8 = "",
};

const Client = struct {
    session: u64 = 0,
    number: u64 = 0,
    op: ?usize = null,
    try_number: u32 = 0,
    asks: usize = 0,
    /// Since when it asks for a session.
    opening: bool = false,
    /// An attempt had no answer, so it may have been carried out.
    uncertain: bool = false,
    waiting: bool = false,
};

const What = union(enum) {
    message: struct { to: usize, from_side: u8, bytes: []u8 },
    request: struct { to: usize, client: usize, try_number: u32, bytes: []u8 },
    reply: struct { client: usize, try_number: u32, bytes: []u8 },
    tick: usize,
    /// The client gives up waiting, or begins something new.
    client: struct { client: usize, try_number: u32 },
    trouble,
    start: usize,
};

const Event = struct {
    at: u64,
    order: u64,
    what: What,

    fn compare(_: void, a: Event, b: Event) std.math.Order {
        return if (a.at != b.at) std.math.order(a.at, b.at) else std.math.order(a.order, b.order);
    }
};

pub const Report = struct { committed: usize = 0, operations: usize = 0, elections: usize = 0, crashes: usize = 0, torn: usize = 0, refused_syncs: usize = 0, decayed: usize = 0, events: usize = 0 };

pub const Sim = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    random: Random,
    now: u64 = 0,
    order: u64 = 0,
    events: std.PriorityQueue(Event, void, Event.compare),
    ids: []raft.NodeId,
    nodes: []Node,
    clients: []Client,
    ops: std.ArrayListUnmanaged(Op) = .empty,
    committed: std.ArrayListUnmanaged(raft.Entry) = .empty,
    leaders: std.AutoHashMapUnmanaged(raft.Term, raft.NodeId) = .empty,
    calm: bool = false,
    end_of_work: u64,
    loss: u32,
    double: u32,
    slow: u32,
    true_clocks: bool,
    /// So many nodes' clocks may be anywhere.
    jumping: usize,
    max_log: usize,
    election_ms: u32,
    report: Report = .{},
    active: *Node = undefined,
    failure: ?anyerror = null,

    fn push(s: *Sim, after: u64, what: What) !void {
        s.order += 1;
        try s.events.push(s.gpa, .{ .at = s.now + after, .order = s.order, .what = what });
    }
    fn alloc(s: *Sim) Allocator {
        return s.arena.allocator();
    }
    fn chance(s: *Sim, in_1000: u32) bool {
        return s.random.uintLessThan(u32, 1000) < in_1000;
    }
    fn delay(s: *Sim) u64 {
        if (s.calm) return s.random.intRangeAtMost(u64, 1, 5);
        return s.random.intRangeAtMost(u64, 1, if (s.chance(s.slow)) 3000 else 20);
    }

    // ---- nodes ----

    fn start(s: *Sim, n: *Node) !void {
        if (n.up) return;
        const file = n.disk.file();
        if (n.disk.shown.items.len == 0) try wal.Log.create(file, n.id, s.ids, @splat(@truncate(n.id)));
        if (!s.calm and s.chance(100)) n.disk.crash_in = s.random.uintLessThan(u32, 4);
        var restored: raft.Raft.Restored = .{};
        n.log = wal.Log.open(s.gpa, file, n.id, s.ids, &restored) catch |err| {
            if (err == error.Crash) return s.fell(n);
            std.debug.print("node {d} doesn't start: {t}\n", .{ n.id, err });
            return error.LogRefused;
        };
        s.report.torn += @intFromBool(n.log.set_aside > 0);
        n.replica = try .init(s.gpa, .{
            .id = n.id,
            .nodes = s.ids,
            .seed = s.random.int(u64),
            .max_append_bytes = 200,
            .election_ms = s.election_ms,
            .max_log_bytes = s.max_log,
        }, n.log.storage(), restored, n.clock());
        n.up = true;
        n.seen_commit = 0;
        n.wakes += 1;
        if (!s.calm and s.chance(300)) n.disk.crash_in = s.random.uintLessThan(u32, 60);
        try s.push(1, .{ .tick = n.id - 1 });
    }

    fn crash(s: *Sim, n: *Node) !void {
        if (!n.up) return;
        n.up = false;
        const decays = s.chance(300) and s.others(n);
        n.replica.deinit();
        n.log.deinit();
        if (decays) {
            const at = n.disk.last_write + s.random.uintLessThan(usize, n.disk.shown.items.len - n.disk.last_write);
            for ([_][]u8{ n.disk.shown.items, n.disk.durable.items }) |b| b[at] ^= 1;
            s.report.decayed += 1;
        }
        try s.fell(n);
    }

    /// Whether the last batch of this node is durable, has entries only, and all others have these: then it may be
    /// lost, and nothing else.
    fn others(s: *Sim, n: *Node) bool {
        const d = &n.disk;
        if (d.dirty.from < d.dirty.to or d.durable.items.len != d.shown.items.len or d.last_write < wal.header_size) return false;
        var r = d.shown.items[d.last_write + wal.batch_header ..];
        while (r.len > 0) {
            if (r[0] != 2) return false;
            r = r[22 + std.mem.readInt(u32, r[18..22], .little) ..];
        }
        const own = n.replica.raft.log.items;
        for (s.nodes) |*x| {
            if (x == n) continue;
            if (!x.up or x.disk.dirty.from < x.disk.dirty.to or x.replica.raft.dirty) return false;
            const theirs = x.replica.raft.log.items;
            if (theirs.len < own.len or (own.len > 0 and theirs[own.len - 1].term != own[own.len - 1].term)) return false;
        }
        return s.nodes.len > 1 and !n.replica.raft.dirty;
    }

    fn fell(s: *Sim, n: *Node) !void {
        try n.disk.crash();
        s.report.crashes += 1;
        try s.push(if (s.calm) 1 else s.random.uintLessThan(u64, if (s.random.boolean()) 50 else 6000), .{ .start = n.id - 1 });
    }

    fn send(ctx: *anyopaque, m: raft.Message) void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.post(m) catch |err| {
            s.failure = err;
        };
    }
    fn post(s: *Sim, m: raft.Message) !void {
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        try wire.encode(m, &w.writer);
        const copies: usize = if (s.calm) 1 else if (s.chance(s.loss)) 0 else if (s.chance(s.double)) 2 else 1;
        for (0..copies) |_| try s.push(s.delay(), .{ .message = .{ .to = m.to - 1, .from_side = s.active.side, .bytes = try s.gpa.dupe(u8, w.written()) } });
    }
    fn reply(ctx: *anyopaque, to: replica.Token, r: replica.Reply) void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.postReply(to, r) catch |err| {
            s.failure = err;
        };
    }
    fn postReply(s: *Sim, to: replica.Token, r: replica.Reply) !void {
        if (!s.calm and s.chance(s.loss)) return;
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        try wire.encodeReply(r, &w.writer);
        try s.push(s.delay(), .{ .reply = .{ .client = @intCast(to >> 32), .try_number = @truncate(to), .bytes = try s.gpa.dupe(u8, w.written()) } });
    }

    fn flush(s: *Sim, n: *Node) !void {
        s.active = n;
        n.replica.flush(.{ .ctx = s, .send = send }, .{ .ctx = s, .reply = reply }) catch |err| {
            if (err != error.StorageFailed) return err;
            return s.crash(n);
        };
        if (s.failure) |err| return err;
        try s.look(n);
    }

    fn look(s: *Sim, n: *Node) !void {
        const r = &n.replica.raft;
        if (r.violations > 0) return error.Violation;
        if (r.role == .leader) {
            const l = try s.leaders.getOrPut(s.gpa, r.term);
            if (!l.found_existing) {
                l.value_ptr.* = n.id;
                s.report.elections += 1;
            }
            if (l.value_ptr.* != n.id) return error.TwoLeaders;
        }
        while (n.seen_commit < r.commit) : (n.seen_commit += 1) {
            const at: usize = @intCast(n.seen_commit);
            const e = r.log.items[at];
            if (at == s.committed.items.len) {
                // However wrong the clocks of a few are, a key doesn't end long before its time.
                if (e.kind == .command and std.mem.readInt(u64, e.data[0..8], .little) > epoch + s.now + 20_000) return error.TimeRanAhead;
                try s.committed.append(s.gpa, .{ .term = e.term, .kind = e.kind, .data = try s.alloc().dupe(u8, e.data) });
            } else {
                const c = s.committed.items[at];
                if (c.term != e.term or c.kind != e.kind or !std.mem.eql(u8, c.data, e.data)) return error.CommittedDiffers;
            }
        }
    }

    // ---- clients ----

    fn ask(s: *Sim, i: usize) !void {
        const c = &s.clients[i];
        c.try_number += 1;
        if (c.op == null) {
            if (s.now >= s.end_of_work) return;
            if (c.session == 0) {
                c.opening = true;
            } else {
                try s.newOp(i);
            }
        }
        c.waiting = true;
        const request: kv.Request = if (c.op) |o| s.ops.items[o].request else .{ .op = .open };
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        try request.encode(&w.writer);
        try s.push(s.delay(), .{ .request = .{ .to = c.asks, .client = i, .try_number = c.try_number, .bytes = try s.gpa.dupe(u8, w.written()) } });
        try s.push(s.random.intRangeAtMost(u64, 100, 2500), .{ .client = .{ .client = i, .try_number = c.try_number } });
    }

    fn newOp(s: *Sim, i: usize) !void {
        const c = &s.clients[i];
        const r = s.random;
        const key = keys[r.uintLessThan(usize, keys.len)];
        const ttl: u64 = if (r.uintLessThan(u8, 3) == 0) r.intRangeAtMost(u64, 1, 3000) else 0;
        const value = try std.fmt.allocPrint(s.alloc(), "{d}", .{s.ops.items.len});
        const kind = r.uintLessThan(u8, 10);
        const op: kv.Request.Op = switch (kind) {
            0...2 => .{ .set = .{ .ttl_ms = ttl, .key = key, .value = value } },
            3 => .{ .delete = .{ .key = key } },
            4...5 => .{ .cas = .{ .version = if (r.boolean()) 0 else s.lastVersion(), .ttl_ms = ttl, .key = key, .value = value } },
            6...8 => .{ .get = .{ .key = key } },
            else => .{ .list = .{ .limit = r.uintLessThan(u32, 6), .prefix = if (r.boolean()) "b" else "", .after = if (r.boolean()) "" else key } },
        };
        var request: kv.Request = .{ .session = c.session, .op = op };
        if (!request.isRead()) {
            c.number += 1;
            request.number = c.number;
        }
        c.op = s.ops.items.len;
        c.uncertain = false;
        try s.ops.append(s.gpa, .{ .client = i, .session = c.session, .number = request.number, .request = request, .began = s.now });
    }

    fn lastVersion(s: *Sim) u64 {
        var i = s.ops.items.len;
        while (i > 0 and i + 10 > s.ops.items.len) {
            i -= 1;
            if (s.ops.items[i].ended != 0 and s.random.boolean()) return s.ops.items[i].reply.version;
        }
        return 1;
    }

    fn told(s: *Sim, i: usize, try_number: u32, bytes: []const u8) !void {
        const c = &s.clients[i];
        const r = try wire.decodeReply(bytes);
        // Late answers to the same question are answers: this client only can't tell them from others here.
        if (try_number != c.try_number) return;
        c.waiting = false;
        switch (r.status) {
            .not_leader, .unknown, .busy, .full => {
                if (r.status == .unknown) c.uncertain = true;
                if (r.status == .full) if (c.op) |o| {
                    const op = &s.ops.items[o];
                    if (!c.uncertain or s.calm) {
                        op.refused = !c.uncertain;
                        c.op = null;
                    }
                };
                c.asks = if (r.leader) |l| l - 1 else s.random.uintLessThan(usize, s.nodes.len);
                c.try_number += 1;
                return s.push(s.random.intRangeAtMost(u64, 1, 100), .{ .client = .{ .client = i, .try_number = c.try_number } });
            },
            .invalid, .old, .session => return error.UnexpectedStatus,
            .ok, .not_found, .version => {},
        }
        if (c.opening) {
            c.opening = false;
            c.session = r.version;
            c.number = 0;
        } else {
            const o = &s.ops.items[c.op.?];
            o.ended = s.now;
            o.reply = r;
            o.got = switch (r.body) {
                .none => "",
                .value, .keys => |b| try s.alloc().dupe(u8, b),
            };
            o.reply.body = .none;
            c.op = null;
            s.report.operations += 1;
        }
        c.try_number += 1;
        try s.push(s.random.uintLessThan(u64, 200), .{ .client = .{ .client = i, .try_number = c.try_number } });
    }

    // ---- what happens ----

    fn trouble(s: *Sim) !void {
        if (s.calm) return;
        const n = &s.nodes[s.random.uintLessThan(usize, s.nodes.len)];
        if (s.chance(200)) n.asleep = s.now + s.random.uintLessThan(u64, 5000);
        if (s.chance(300)) for (s.nodes[0..s.jumping]) |*x| {
            const year = 365 * 24 * 3600 * 1000;
            x.wall_offset = switch (s.random.uintLessThan(u8, 3)) {
                0 => 0,
                1 => year,
                else => 0 -% @as(u64, year),
            };
        };
        switch (s.random.uintLessThan(u8, 6)) {
            0, 1 => try s.crash(n),
            2 => for (s.nodes) |*x| {
                x.side = s.random.uintLessThan(u8, 2);
            },
            3 => n.side = 2 + s.random.uintLessThan(u8, 2),
            else => for (s.nodes) |*x| {
                x.side = 0;
            },
        }
        try s.push(s.random.uintLessThan(u64, 4000), .trouble);
    }

    fn run(s: *Sim, until: u64) !void {
        while (s.events.peek()) |first| {
            if (first.at > until) break;
            const e = s.events.pop().?;
            s.now = e.at;
            const sleeper: ?*Node = switch (e.what) {
                .message => |m| &s.nodes[m.to],
                .request => |q| &s.nodes[q.to],
                .tick => |i| &s.nodes[i],
                else => null,
            };
            if (sleeper) |n| if (n.asleep > s.now and n.up) {
                try s.push(n.asleep - s.now, e.what);
                continue;
            };
            s.report.events += 1;
            switch (e.what) {
                .message => |m| {
                    defer s.gpa.free(m.bytes);
                    const n = &s.nodes[m.to];
                    if (!n.up or (n.side != m.from_side and !s.calm)) continue;
                    var arena = std.heap.ArenaAllocator.init(s.gpa);
                    defer arena.deinit();
                    n.replica.raft.wall_ms = n.wall();
                    n.replica.step(try wire.decode(arena.allocator(), m.bytes)) catch |err| {
                        if (err != error.StorageFailed) return err;
                        try s.crash(n);
                        continue;
                    };
                    // Several messages may be handled before one flush.
                    if (s.random.uintLessThan(u8, 4) > 0) try s.flush(n);
                },
                .request => |q| {
                    defer s.gpa.free(q.bytes);
                    const n = &s.nodes[q.to];
                    if (!n.up) continue;
                    s.active = n;
                    try n.replica.request(@as(u64, q.client) << 32 | q.try_number, q.bytes, n.wall(), .{ .ctx = s, .reply = reply });
                    if (s.random.uintLessThan(u8, 4) > 0) try s.flush(n);
                },
                .reply => |r| {
                    defer s.gpa.free(r.bytes);
                    try s.told(r.client, r.try_number, r.bytes);
                },
                .tick => |i| {
                    const n = &s.nodes[i];
                    if (!n.up) continue;
                    n.replica.raft.wall_ms = n.wall();
                    try n.replica.raft.tick(n.clock());
                    try s.flush(n);
                    if (n.up) try s.push(10, .{ .tick = i });
                },
                .client => |c| {
                    if (c.try_number != s.clients[c.client].try_number) continue;
                    if (s.clients[c.client].waiting) s.clients[c.client].uncertain = true;
                    if (s.random.uintLessThan(u8, 3) == 0) s.clients[c.client].asks = s.random.uintLessThan(usize, s.nodes.len);
                    try s.ask(c.client);
                },
                .trouble => try s.trouble(),
                .start => |i| try s.start(&s.nodes[i]),
            }
        }
        s.now = until;
    }

    // ---- the verdict ----

    const Value = struct { value: []const u8, version: u64, ends: u64 };
    const Done = struct { index: u64, status: kv.Status, version: u64 };
    const Id = struct { session: u64, number: u64 };

    /// Carries out the committed entries in the plainest way there is, and compares every answer.
    fn judge(s: *Sim) !void {
        const a = s.alloc();
        var state: std.StringArrayHashMapUnmanaged(Value) = .empty;
        var done: std.AutoHashMapUnmanaged(Id, Done) = .empty;
        var time: u64 = 0;

        const reads = try a.alloc(usize, s.ops.items.len);
        var read_count: usize = 0;
        for (s.ops.items, 0..) |o, i| if (o.ended != 0 and o.request.isRead()) {
            reads[read_count] = i;
            read_count += 1;
        };
        std.mem.sort(usize, reads[0..read_count], s, struct {
            fn less(x: *Sim, l: usize, r: usize) bool {
                return x.ops.items[l].reply.index < x.ops.items[r].reply.index;
            }
        }.less);
        var next_read: usize = 0;

        for (0..s.committed.items.len + 1) |index| {
            if (index > 0) if (s.committed.items[index - 1].kind == .command) {
                const e = s.committed.items[index - 1];
                time = @max(time, std.mem.readInt(u64, e.data[0..8], .little));
                var i: usize = 0;
                while (i < state.count()) {
                    if (state.values()[i].ends <= time) state.swapRemoveAt(i) else i += 1;
                }
                const q = try kv.Request.decode(e.data[8..]);
                const id: Id = .{ .session = q.session, .number = q.number };
                if (q.op != .open and q.op != .clock and !done.contains(id)) {
                    var d: Done = .{ .index = index, .status = .ok, .version = index };
                    switch (q.op) {
                        .set => |o| try state.put(a, o.key, .{ .value = o.value, .version = index, .ends = if (o.ttl_ms == 0) std.math.maxInt(u64) else time + o.ttl_ms }),
                        .delete => |o| if (!state.swapRemove(o.key)) {
                            d.status = .not_found;
                            d.version = 0;
                        },
                        .cas => |o| {
                            const have = if (state.get(o.key)) |v| v.version else 0;
                            if (have == o.version) {
                                try state.put(a, o.key, .{ .value = o.value, .version = index, .ends = if (o.ttl_ms == 0) std.math.maxInt(u64) else time + o.ttl_ms });
                            } else {
                                d.status = .version;
                                d.version = have;
                            }
                        },
                        else => return error.ReadInTheLog,
                    }
                    try done.put(a, id, d);
                }
            };
            while (next_read < read_count) : (next_read += 1) {
                const o = s.ops.items[reads[next_read]];
                if (o.reply.index != index) break;
                switch (o.request.op) {
                    .get => |g| if (state.get(g.key)) |v| {
                        if (o.reply.status != .ok or o.reply.version != v.version or !std.mem.eql(u8, o.got, v.value)) return error.WrongValue;
                        if (s.true_clocks and v.ends <= epoch + o.began) return error.EndedValue;
                    } else if (o.reply.status != .not_found) return error.WrongValue,
                    .list => |l| try s.judgeList(l.prefix, l.after, l.limit, &state, o.got),
                    else => unreachable,
                }
            }
        }
        if (next_read != read_count) return error.ReadOfTheFuture;

        // Where each request took place, against the time.
        const Point = struct { at: u64, place: u64, begins: bool, write: bool };
        var points: std.ArrayListUnmanaged(Point) = .empty;
        for (s.ops.items) |o| {
            if (o.refused and done.contains(.{ .session = o.session, .number = o.number })) return error.RefusedAndDone;
            if (o.ended == 0) continue;
            const write = !o.request.isRead();
            const place = if (write) place: {
                const d = done.get(.{ .session = o.session, .number = o.number }) orelse return error.ConfirmedAndLost;
                if (d.status != o.reply.status or d.version != o.reply.version) return error.WrongResult;
                break :place d.index;
            } else o.reply.index;
            try points.append(a, .{ .at = o.began, .place = place, .begins = true, .write = write });
            try points.append(a, .{ .at = o.ended, .place = place, .begins = false, .write = write });
        }
        std.mem.sort(Point, points.items, {}, struct {
            fn less(_: void, l: Point, r: Point) bool {
                return if (l.at != r.at) l.at < r.at else l.begins and !r.begins;
            }
        }.less);
        var ended: u64 = 0;
        for (points.items) |p| {
            if (!p.begins) ended = @max(ended, p.place) else if (p.place < ended or (p.write and p.place == ended)) return error.OutOfOrder;
        }
    }

    fn judgeList(s: *Sim, prefix: []const u8, after: []const u8, limit: u32, state: *std.StringArrayHashMapUnmanaged(Value), got: []const u8) !void {
        _ = s;
        var sorted = keys;
        std.mem.sort([]const u8, &sorted, {}, struct {
            fn less(_: void, l: []const u8, r: []const u8) bool {
                return std.mem.lessThan(u8, l, r);
            }
        }.less);
        var it: wire.Keys = .init(got);
        var n: u32 = 0;
        for (sorted) |k| {
            if (n == limit) break;
            if (!state.contains(k) or !std.mem.startsWith(u8, k, prefix) or !std.mem.lessThan(u8, after, k)) continue;
            n += 1;
            const g = try it.next() orelse return error.WrongList;
            if (!std.mem.eql(u8, g, k)) return error.WrongList;
        }
        if (try it.next() != null) return error.WrongList;
    }
};

/// One cluster's life, from one seed.
pub fn one(gpa: Allocator, seed: u64) !Report {
    var prng: Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const count = ([_]usize{ 1, 2, 3, 3, 3, 4, 5, 5 })[random.uintLessThan(usize, 8)];
    var s: Sim = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .random = random,
        .events = .empty,
        .ids = &.{},
        .nodes = &.{},
        .clients = &.{},
        .end_of_work = random.intRangeAtMost(u64, 5_000, 40_000),
        .loss = random.uintLessThan(u32, 200),
        .double = random.uintLessThan(u32, 200),
        .slow = random.uintLessThan(u32, 100),
        .true_clocks = random.boolean(),
        .jumping = 0,
        .max_log = if (random.uintLessThan(u8, 4) == 0) random.intRangeAtMost(usize, 1000, 6000) else 1 << 30,
        .election_ms = random.intRangeAtMost(u32, 200, 1200),
    };
    defer {
        while (s.events.pop()) |e| switch (e.what) {
            .message => |m| gpa.free(m.bytes),
            .request => |m| gpa.free(m.bytes),
            .reply => |m| gpa.free(m.bytes),
            else => {},
        };
        s.events.deinit(gpa);
        s.ops.deinit(gpa);
        s.committed.deinit(gpa);
        s.leaders.deinit(gpa);
        s.arena.deinit();
    }
    s.ids = try s.alloc().alloc(raft.NodeId, count);
    for (s.ids, 1..) |*id, i| id.* = i;
    if (!s.true_clocks and random.boolean()) s.jumping = (count - 1) / 2;
    s.nodes = try s.alloc().alloc(Node, count);
    for (s.nodes, s.ids) |*n, id| n.* = .{
        .sim = &s,
        .id = id,
        .disk = .{ .gpa = gpa, .random = random, .sector = ([_]usize{ 16, 64, 512 })[random.uintLessThan(usize, 3)] },
        .rate = if (s.true_clocks) 1000 else random.intRangeAtMost(u64, 900, 1100),
        .wall_offset = if (s.true_clocks) 0 else random.uintLessThan(u64, 5000),
    };
    defer for (s.nodes) |*n| {
        if (n.up) {
            n.replica.deinit();
            n.log.deinit();
        }
        n.disk.deinit();
    };
    s.clients = try s.alloc().alloc(Client, random.intRangeAtMost(usize, 1, 6));
    for (s.clients, 0..) |*c, i| {
        c.* = .{ .asks = random.uintLessThan(usize, count) };
        try s.push(random.uintLessThan(u64, 2000), .{ .client = .{ .client = i, .try_number = 0 } });
    }
    for (s.nodes) |*n| try s.start(n);
    try s.push(random.uintLessThan(u64, 5000), .trouble);
    try s.run(s.end_of_work);

    s.calm = true;
    for (s.nodes) |*n| {
        n.side = 0;
        n.asleep = 0;
        n.disk.crash_in = null;
        try s.start(n);
    }
    try s.run(s.now + 20_000);
    for (s.clients) |c| if (c.op != null) return error.NoAnswer;
    for (s.nodes) |*n| {
        if (n.replica.raft.clusterTime()) |t| if (@max(t, epoch + s.now) - @min(t, epoch + s.now) > 20_000) return error.WrongTime;
        if (n.replica.store.applied != s.committed.items.len) return error.LeftBehind;
        if (n.replica.store.digest() != s.nodes[0].replica.store.digest()) return error.NodesDiffer;
    }
    try s.judge();
    s.report.committed = s.committed.items.len;
    for (s.nodes) |n| s.report.refused_syncs += n.disk.failures;
    return s.report;
}

/// Three nodes and no time: any message comes at any moment or never, any node loses patience or its memory at any
/// moment. Finds what needs an unlikely order of a few events, such as figure 8 of the Raft paper.
pub fn disorder(gpa: Allocator, seed: u64) !Report {
    const One = struct {
        disk: Disk,
        log: wal.Log = undefined,
        raft: raft.Raft = undefined,
        now: u64 = 0,
        seen: raft.Index = 0,
        up: bool = false,
    };
    const World = struct {
        const World = @This();
        gpa: Allocator,
        arena: std.heap.ArenaAllocator,
        random: Random,
        ids: []const raft.NodeId,
        nodes: []One,
        bag: std.ArrayListUnmanaged([]u8) = .empty,
        committed: std.ArrayListUnmanaged(raft.Entry) = .empty,
        leaders: std.AutoHashMapUnmanaged(raft.Term, raft.NodeId) = .empty,
        failure: ?anyerror = null,
        report: Report = .{},

        fn send(ctx: *anyopaque, m: raft.Message) void {
            const w: *World = @ptrCast(@alignCast(ctx));
            w.put(m) catch |err| {
                w.failure = err;
            };
        }
        fn put(w: *World, m: raft.Message) !void {
            var out: std.Io.Writer.Allocating = .init(w.arena.allocator());
            try wire.encode(m, &out.writer);
            try w.bag.append(w.gpa, out.written());
        }
        fn start(w: *World, i: usize) !void {
            const n = &w.nodes[i];
            const file = n.disk.file();
            if (n.disk.shown.items.len == 0) try wal.Log.create(file, w.ids[i], w.ids, @splat(1));
            var restored: raft.Raft.Restored = .{};
            n.log = try .open(w.gpa, file, w.ids[i], w.ids, &restored);
            n.raft = try .init(w.gpa, .{ .id = w.ids[i], .nodes = w.ids, .seed = w.random.int(u64), .max_append_bytes = 40 }, n.log.storage(), restored, n.now);
            n.seen = 0;
            n.up = true;
        }
        fn stop(w: *World, i: usize) !void {
            const n = &w.nodes[i];
            if (!n.up) return;
            n.up = false;
            n.raft.deinit();
            n.log.deinit();
            try n.disk.crash();
        }
        fn flush(w: *World, i: usize) !void {
            const n = &w.nodes[i];
            if (w.random.uintLessThan(u8, 30) == 0) n.disk.crash_in = 0;
            n.raft.flush(.{ .ctx = w, .send = send }) catch |err| {
                if (err != error.StorageFailed) return err;
                try w.stop(i);
                return w.start(i);
            };
            n.disk.crash_in = null;
            if (w.failure) |err| return err;
            if (n.raft.violations > 0) return error.Violation;
            if (n.raft.role == .leader) {
                const l = try w.leaders.getOrPut(w.gpa, n.raft.term);
                if (!l.found_existing) {
                    l.value_ptr.* = w.ids[i];
                    w.report.elections += 1;
                }
                if (l.value_ptr.* != w.ids[i]) return error.TwoLeaders;
            }
            while (n.seen < n.raft.commit) : (n.seen += 1) {
                const at: usize = @intCast(n.seen);
                const e = n.raft.log.items[at];
                if (at == w.committed.items.len) {
                    try w.committed.append(w.gpa, .{ .term = e.term, .kind = e.kind, .data = try w.arena.allocator().dupe(u8, e.data) });
                } else if (w.committed.items[at].term != e.term or !std.mem.eql(u8, w.committed.items[at].data, e.data)) return error.CommittedDiffers;
            }
        }
    };
    var prng: Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var w: World = .{ .gpa = gpa, .arena = .init(gpa), .random = r, .ids = if (r.boolean()) &.{ 1, 2, 3 } else &.{ 1, 2, 3, 4, 5 }, .nodes = undefined };
    var nodes: [5]One = undefined;
    w.nodes = nodes[0..w.ids.len];
    for (w.nodes) |*n| n.* = .{ .disk = .{ .gpa = gpa, .random = r, .sector = 64 } };
    defer {
        for (w.nodes) |*n| {
            if (n.up) {
                n.raft.deinit();
                n.log.deinit();
            }
            n.disk.deinit();
        }
        w.bag.deinit(gpa);
        w.committed.deinit(gpa);
        w.leaders.deinit(gpa);
        w.arena.deinit();
    }
    for (0..w.nodes.len) |i| try w.start(i);
    const forget = r.intRangeAtMost(usize, 5, 40);
    const crashes = r.uintLessThan(u8, 12);
    const messages = crashes + r.intRangeAtMost(u8, 45, 80);
    const proposals = messages + r.intRangeAtMost(u8, 1, 7);
    // How often patience ends, in thousandths.
    const impatience = r.intRangeAtMost(u32, 20, 600);
    for (0..r.intRangeAtMost(usize, 100, 600)) |_| {
        w.report.events += 1;
        var i = r.uintLessThan(usize, w.nodes.len);
        const kind = r.uintLessThan(u8, 100);
        if (kind < crashes) {
            try w.stop(i);
            try w.start(i);
            w.report.crashes += 1;
        } else if (kind < messages and w.bag.items.len > 0) {
            const at = r.uintLessThan(usize, w.bag.items.len);
            const bytes = if (r.uintLessThan(u8, 10) == 0) w.bag.items[at] else w.bag.swapRemove(at);
            const m = try wire.decode(w.arena.allocator(), bytes);
            i = @intCast(m.to - 1);
            try w.nodes[i].raft.step(m);
        } else if (kind < proposals) {
            _ = w.nodes[i].raft.propose(&.{ @truncate(w.report.events), @truncate(w.report.events >> 8) }) catch {};
            w.report.operations += 1;
        } else {
            const n = &w.nodes[i];
            n.now += if (r.uintLessThan(u32, 1000) < impatience) 2000 else 100;
            try n.raft.tick(n.now);
        }
        if (r.uintLessThan(u8, 5) > 0) try w.flush(i);
        while (w.bag.items.len > forget) _ = w.bag.swapRemove(r.uintLessThan(usize, w.bag.items.len));
    }
    w.report.committed = w.committed.items.len;
    return w.report;
}
