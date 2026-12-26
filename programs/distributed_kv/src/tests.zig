//! Tests of the parts together; what each rule is for is in `tools/mutations.txt`.

const std = @import("std");
const raft = @import("raft.zig");
const wal = @import("wal.zig");
const kv = @import("kv.zig");
const wire = @import("wire.zig");
const sim = @import("sim.zig");
const net = @import("net.zig");
const node = @import("node.zig");
const disk = @import("disk.zig");
const client = @import("client.zig");
const secure = @import("secure.zig");
const replica = @import("replica.zig");
const testing = std.testing;
const gpa = testing.allocator;

/// Finds leaks as `testing.allocator` does, which on macOS takes most of its time for stack traces.
const Quick = std.heap.DebugAllocator(.{ .stack_trace_frames = 0 });

fn worlds(comptime world: anytype, count: u64) !void {
    var quick: Quick = .init;
    for (0..count) |seed| _ = world(quick.allocator(), seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
    try testing.expectEqual(.ok, quick.deinit());
}

test "clusters in a bad world stay right" {
    try worlds(sim.one, 150);
}

test "clusters without any order stay right" {
    try worlds(sim.disorder, 1500);
}

// ---- Raft, one node and what it says ----

/// One node of five, whose storage only counts.
const Bench = struct {
    r: raft.Raft,
    sent: std.ArrayListUnmanaged(raft.Message) = .empty,
    arena: std.heap.ArenaAllocator,
    now: u64 = 0,
    saved_term: raft.Term = 0,
    saved_vote: ?raft.NodeId = null,
    synced_vote: ?raft.NodeId = null,
    broken: bool = false,

    fn init(self: *Bench, from: raft.Raft.Restored) !void {
        self.* = .{ .r = undefined, .arena = .init(gpa) };
        self.r = try .init(gpa, .{ .id = 1, .nodes = &.{ 1, 2, 3, 4, 5 }, .seed = 1 }, .{ .ctx = self, .vtable = &.{ .state = state, .append = append, .sync = sync } }, from, 0);
    }
    fn deinit(self: *Bench) void {
        self.r.deinit();
        self.sent.deinit(gpa);
        self.arena.deinit();
    }
    fn of(ctx: *anyopaque) *Bench {
        return @ptrCast(@alignCast(ctx));
    }
    fn state(ctx: *anyopaque, term: raft.Term, vote: ?raft.NodeId) !void {
        of(ctx).saved_term = term;
        of(ctx).saved_vote = vote;
    }
    fn append(_: *anyopaque, _: raft.Index, _: []const raft.Entry) !void {}
    fn sync(ctx: *anyopaque) !void {
        if (of(ctx).broken) return error.Broken;
        of(ctx).synced_vote = of(ctx).saved_vote;
    }
    fn send(ctx: *anyopaque, m: raft.Message) void {
        const self = of(ctx);
        var copy = m;
        if (copy.body == .append) copy.body.append.entries = self.arena.allocator().dupe(raft.Entry, m.body.append.entries) catch return;
        self.sent.append(gpa, copy) catch {};
    }
    fn flush(self: *Bench) !void {
        self.sent.clearRetainingCapacity();
        try self.r.flush(.{ .ctx = self, .send = send });
    }
    fn tick(self: *Bench, ms: u64) !void {
        self.now += ms;
        try self.r.tick(self.now);
        try self.flush();
    }
    fn hear(self: *Bench, from: raft.NodeId, term: raft.Term, body: raft.Message.Body) !void {
        try self.r.step(.{ .from = from, .to = 1, .term = term, .body = body });
        try self.flush();
    }
    /// Elected in the term after the present one, by 2 and 3.
    fn lead(self: *Bench) !raft.Term {
        try self.tick(2000);
        const term = self.r.term + 1;
        for ([_]u64{ 2, 3 }) |id| try self.hear(id, term, .{ .vote_answer = .{ .granted = true, .pre = true } });
        for ([_]u64{ 2, 3 }) |id| try self.hear(id, term, .{ .vote_answer = .{ .granted = true, .pre = false } });
        try testing.expectEqual(.leader, self.r.role);
        try testing.expectEqual(term, self.r.term);
        return term;
    }
    fn restored(terms: []const raft.Term) !raft.Raft.Restored {
        var x: raft.Raft.Restored = .{ .term = if (terms.len > 0) terms[terms.len - 1] else 0 };
        for (terms) |t| try x.log.append(gpa, .{ .term = t, .kind = .command, .data = try gpa.dupe(u8, "x") });
        return x;
    }
};

fn voteFor(last_index: raft.Index, last_term: raft.Term) raft.Message.Body {
    return .{ .vote = .{ .last_index = last_index, .last_term = last_term, .pre = false } };
}

test "one vote in a term, on the disk before it is given" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.hear(3, 5, voteFor(0, 0));
    try testing.expect(b.sent.items[0].body.vote_answer.granted);
    try testing.expectEqual(3, b.synced_vote);
    try testing.expectEqual(5, b.saved_term);
    try b.hear(2, 5, voteFor(0, 0));
    try testing.expect(!b.sent.items[0].body.vote_answer.granted);
    // A leader of that term changes nothing about it.
    try b.hear(4, 5, .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 1, .entries = &.{} } });
    try b.hear(2, 5, voteFor(0, 0));
    try testing.expect(!b.sent.items[0].body.vote_answer.granted);
    // The same again, as when the answer was lost.
    try b.hear(3, 5, voteFor(0, 0));
    try testing.expect(b.sent.items[0].body.vote_answer.granted);
}

test "no vote for a node that knows less" {
    var b: Bench = undefined;
    try b.init(try Bench.restored(&.{ 1, 3 }));
    defer b.deinit();
    for ([_][2]u64{ .{ 1, 3 }, .{ 9, 2 }, .{ 0, 0 } }, 4..) |v, term| {
        try b.hear(2, term, voteFor(v[0], v[1]));
        try testing.expect(!b.sent.items[0].body.vote_answer.granted);
    }
    try b.hear(2, 9, voteFor(2, 3));
    try testing.expect(b.sent.items[0].body.vote_answer.granted);
}

test "nothing leaves when the disk fails, and nothing ever after" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    b.broken = true;
    try testing.expectError(error.StorageFailed, b.hear(3, 5, voteFor(0, 0)));
    try testing.expectEqual(0, b.sent.items.len);
    b.broken = false;
    try testing.expectError(error.StorageFailed, b.hear(3, 5, voteFor(0, 0)));
    try testing.expectError(error.StorageFailed, b.r.tick(10_000));
    try testing.expectError(error.StorageFailed, b.flush());
}

test "an entry of an earlier term is committed only with one of this term" {
    // Figure 8 of the paper: entry 2 on a majority could still be replaced.
    var b: Bench = undefined;
    try b.init(try Bench.restored(&.{ 1, 2 }));
    defer b.deinit();
    const term = try b.lead();
    for ([_]u64{ 2, 3 }) |id| try b.hear(id, term, .{ .append_answer = .{ .ok = true, .match = 2, .round = 0 } });
    try testing.expectEqual(0, b.r.commit);
    try b.hear(2, term, .{ .append_answer = .{ .ok = true, .match = 3, .round = 0 } });
    try testing.expectEqual(0, b.r.commit);
    try b.hear(3, term, .{ .append_answer = .{ .ok = true, .match = 3, .round = 0 } });
    try testing.expectEqual(3, b.r.commit);
}

test "a leader that no majority answers gives up" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const term = try b.lead();
    for (0..30) |_| {
        try b.tick(100);
        for ([_]u64{ 2, 3 }) |id| try b.hear(id, term, .{ .append_answer = .{ .ok = false, .match = 0, .round = 0 } });
    }
    try testing.expectEqual(.leader, b.r.role);
    for (0..30) |_| {
        try b.tick(100);
        try b.hear(2, term, .{ .append_answer = .{ .ok = false, .match = 0, .round = 0 } });
    }
    try testing.expect(b.r.role != .leader);
    try testing.expectError(error.NotLeader, b.r.propose("x"));
    try testing.expectError(error.NotLeader, b.r.read());
}

test "a read waits until a majority still follows" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const term = try b.lead();
    for ([_]u64{ 2, 3 }) |id| try b.hear(id, term, .{ .append_answer = .{ .ok = true, .match = 1, .round = 0 } });
    while (b.r.committed()) |_| {}
    const first = try b.r.read();
    try b.flush();
    const second = try b.r.read();
    try b.flush();
    try testing.expect(second.round > first.round);
    try testing.expectEqual(.waiting, b.r.readable(first));
    const ok: raft.Message.AppendAnswer = .{ .ok = true, .match = 1, .round = first.round };
    try b.hear(2, term, .{ .append_answer = ok });
    // The same one twice is no majority.
    try b.hear(2, term, .{ .append_answer = ok });
    try testing.expectEqual(.waiting, b.r.readable(first));
    try b.hear(3, term, .{ .append_answer = ok });
    try testing.expectEqual(.ready, b.r.readable(first));
    // Asked before the second read, so it says nothing about that one.
    try testing.expectEqual(.waiting, b.r.readable(second));
    try b.hear(4, term + 1, .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 1, .entries = &.{} } });
    try testing.expectEqual(.lost, b.r.readable(first));
}

test "who hears a leader doesn't help to replace it" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const ask: raft.Message.Body = .{ .vote = .{ .last_index = 9, .last_term = 1, .pre = true } };
    try b.hear(4, 1, .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 1, .entries = &.{} } });
    try b.hear(2, 2, ask);
    try testing.expect(!b.sent.items[0].body.vote_answer.granted);
    try testing.expectEqual(1, b.r.term);
    b.now += 1000;
    try b.r.tick(b.now);
    try b.hear(2, 2, ask);
    try testing.expect(b.sent.items[b.sent.items.len - 1].body.vote_answer.granted);
    // Only the real vote changes the term.
    try testing.expectEqual(1, b.r.term);
}

test "what no member says changes nothing" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const e = [_]raft.Entry{ .{ .term = 1, .kind = .command, .data = "a" }, .{ .term = 1, .kind = .command, .data = "b" } };
    try b.hear(2, 1, .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 2, .round = 1, .entries = &e } });
    try testing.expectEqual(2, b.r.commit);
    const other = [_]raft.Entry{.{ .term = 2, .kind = .command, .data = "c" }};
    const max = std.math.maxInt(u64);
    const bad = [_]raft.Message{
        // Strangers, and what is for others.
        .{ .from = 9, .to = 1, .term = 7, .body = voteFor(max, max) },
        .{ .from = 1, .to = 1, .term = 7, .body = voteFor(max, max) },
        .{ .from = 2, .to = 3, .term = 7, .body = voteFor(max, max) },
        // Terms that don't exist, or leave no room for the next.
        .{ .from = 2, .to = 1, .term = 0, .body = voteFor(max, max) },
        .{ .from = 2, .to = 1, .term = max, .body = voteFor(max, max) },
        // A second leader in one term.
        .{ .from = 3, .to = 1, .term = 1, .body = .{ .append = .{ .prev_index = 2, .prev_term = 1, .commit = 2, .round = 1, .entries = &.{} } } },
        // Other entries than the committed ones.
        .{ .from = 2, .to = 1, .term = 1, .body = .{ .append = .{ .prev_index = max, .prev_term = 1, .commit = max, .round = max, .entries = &e } } },
        .{ .from = 2, .to = 1, .term = 1, .body = .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 1, .entries = &other } } },
    };
    for (bad, 1..) |m, n| {
        try b.r.step(m);
        try testing.expectEqual(n, b.r.violations);
        try testing.expectEqual(1, b.r.term);
        try testing.expectEqual(2, b.r.lastIndex());
    }
    // Terms that go back within a log, and behind the entry before.
    const back = [_]raft.Entry{ .{ .term = 2, .kind = .noop, .data = "" }, .{ .term = 1, .kind = .noop, .data = "" } };
    for ([_][]const raft.Entry{ &back, back[1..] }, [_]raft.Term{ 1, 2 }) |entries, prev_term| {
        var x: Bench = undefined;
        try x.init(try Bench.restored(&.{prev_term}));
        defer x.deinit();
        try x.r.step(.{ .from = 2, .to = 1, .term = 3, .body = .{ .append = .{ .prev_index = 1, .prev_term = prev_term, .commit = 0, .round = 1, .entries = entries } } });
        try testing.expectEqual(1, x.r.violations);
        try testing.expectEqual(1, x.r.lastIndex());
    }
    try b.r.step(.{ .from = 2, .to = 1, .term = 2, .body = .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 1, .entries = &other } } });
    try b.r.step(.{ .from = 2, .to = 1, .term = 2, .body = .{ .append = .{ .prev_index = 1, .prev_term = 2, .commit = 0, .round = 1, .entries = &.{} } } });
    try testing.expectEqual(bad.len + 2, b.r.violations);
    try testing.expectEqualStrings("b", b.r.log.items[1].data);
    const term = try b.lead();
    for ([_]raft.Message.AppendAnswer{ .{ .ok = true, .match = max, .round = 0 }, .{ .ok = false, .match = 1, .round = max } }) |a| {
        const before = b.r.violations;
        try b.hear(2, term, .{ .append_answer = a });
        try testing.expectEqual(before + 1, b.r.violations);
    }
    try b.hear(2, term, .{ .append_answer = .{ .ok = false, .match = max, .round = 0 } });
    try b.hear(2, term, .{ .append_answer = .{ .ok = false, .match = 0, .round = 0 } });
}

test "an election at the last term there is" {
    var b: Bench = undefined;
    try b.init(.{ .term = raft.max_term - 1 });
    defer b.deinit();
    try b.tick(5000);
    try testing.expectEqual(.follower, b.r.role);
    try b.hear(2, raft.max_term, voteFor(0, 0));
    try b.tick(5000);
}

test "a log has a limit" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    _ = try b.lead();
    b.r.config.max_log_bytes = b.r.log_bytes + raft.Entry.overhead + 10;
    try testing.expectError(error.LogFull, b.r.propose("12345678901"));
    _ = try b.r.propose("1234567890");
    try testing.expectError(error.LogFull, b.r.propose(""));
}

test "configurations that can't be" {
    const s: raft.Storage = undefined;
    for ([_]raft.Config{
        .{ .id = 1, .nodes = &.{}, .seed = 1 },
        .{ .id = 1, .nodes = &.{ 2, 3 }, .seed = 1 },
        .{ .id = 1, .nodes = &.{ 1, 2, 2 }, .seed = 1 },
        .{ .id = 1, .nodes = &.{ 1, 1 }, .seed = 1 },
        .{ .id = 1, .nodes = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, .seed = 1 },
        .{ .id = 1, .nodes = &.{1}, .election_ms = 100, .heartbeat_ms = 100, .seed = 1 },
    }) |config| try testing.expectError(error.InvalidConfig, raft.Raft.init(gpa, config, s, .{}, 0));
}

// ---- the log ----

const Scratch = struct {
    path: [:0]u8,

    fn init() !Scratch {
        const base = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
        const s: Scratch = .{ .path = try std.fmt.allocPrintSentinel(gpa, "{s}/kv-test-{x}", .{ std.mem.trimEnd(u8, base, "/"), net.random(8) }, 0) };
        if (std.c.mkdir(s.path, 0o700) != 0) return error.NoScratch;
        return s;
    }
    fn child(s: Scratch, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ s.path, name }, 0);
    }
    fn deinit(s: Scratch) void {
        for ([_][]const u8{ "raft.log", "raft.log.new", "raft.log.damaged-0", "raft.log.damaged-1", "lock" }) |name| {
            const p = s.child(name) catch continue;
            defer gpa.free(p);
            _ = std.c.unlink(p);
        }
        _ = std.c.rmdir(s.path);
        gpa.free(s.path);
    }
    fn bytes(s: Scratch, name: []const u8) ![]u8 {
        const p = try s.child(name);
        defer gpa.free(p);
        const fd = std.c.open(p, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return error.NotThere;
        defer _ = std.c.close(fd);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            try out.appendSlice(gpa, buf[0..@intCast(n)]);
        }
        return out.toOwnedSlice(gpa);
    }
    fn put(s: Scratch, name: []const u8, b: []const u8) !void {
        const p = try s.child(name);
        defer gpa.free(p);
        const fd = std.c.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.CannotWrite;
        defer _ = std.c.close(fd);
        if (std.c.write(fd, b.ptr, b.len) != b.len) return error.CannotWrite;
    }
};

const three = [_]raft.NodeId{ 1, 2, 3 };

const Opened = struct {
    dir: disk.Dir,
    log: wal.Log,
    restored: raft.Raft.Restored,

    fn open(self: *Opened, path: [:0]const u8, create: bool) !void {
        self.dir = try .open(path, create, 1, &three, @splat(7));
        errdefer self.dir.close();
        self.restored = .{};
        self.log = try .open(gpa, self.dir.file(), 1, &three, &self.restored);
    }
    fn close(self: *Opened) void {
        for (self.restored.log.items) |e| gpa.free(e.data);
        self.restored.log.deinit(gpa);
        self.log.deinit();
        self.dir.close();
    }
};

/// Three batches: a vote and entries 1 and 2; entry 2 anew and 3; another vote.
fn sample(s: Scratch) ![3]u64 {
    var o: Opened = undefined;
    try o.open(s.path, true);
    defer o.close();
    const st = o.log.storage();
    var ends: [3]u64 = undefined;
    try st.vtable.state(st.ctx, 1, 2);
    try st.vtable.append(st.ctx, 1, &.{ .{ .term = 1, .kind = .noop, .data = "" }, .{ .term = 1, .kind = .command, .data = "two" } });
    try st.vtable.sync(st.ctx);
    ends[0] = o.log.size;
    try st.vtable.append(st.ctx, 2, &.{ .{ .term = 2, .kind = .command, .data = "2" }, .{ .term = 2, .kind = .command, .data = "three" } });
    try st.vtable.sync(st.ctx);
    ends[1] = o.log.size;
    try st.vtable.state(st.ctx, 5, null);
    try st.vtable.sync(st.ctx);
    ends[2] = o.log.size;
    return ends;
}

fn expectState(x: raft.Raft.Restored, batches: usize) !void {
    const terms = [_]raft.Term{ 0, 1, 1, 5 };
    const votes = [_]?raft.NodeId{ null, 2, 2, null };
    const data = [_][]const []const u8{ &.{}, &.{ "", "two" }, &.{ "", "2", "three" }, &.{ "", "2", "three" } };
    try testing.expectEqual(terms[batches], x.term);
    try testing.expectEqual(votes[batches], x.vote);
    try testing.expectEqual(data[batches].len, x.log.items.len);
    for (data[batches], x.log.items) |want, e| try testing.expectEqualStrings(want, e.data);
}

test "a log cut anywhere gives what was whole, and keeps the rest beside it" {
    const s = try Scratch.init();
    defer s.deinit();
    const ends = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    for (0..whole.len + 1) |cut| {
        try s.put("raft.log", whole[0..cut]);
        var o: Opened = undefined;
        if (cut < wal.header_size) {
            try testing.expectError(error.NotALog, o.open(s.path, false));
            continue;
        }
        try o.open(s.path, false);
        defer o.close();
        var batches: usize = 0;
        while (batches < 3 and ends[batches] <= cut) batches += 1;
        try expectState(o.restored, batches);
        const end = if (batches == 0) wal.header_size else ends[batches - 1];
        try testing.expectEqual(cut - end, o.log.set_aside);
        const now = try s.bytes("raft.log");
        defer gpa.free(now);
        try testing.expectEqualStrings(whole[0..@intCast(end)], now[0..@intCast(end)]);
        try testing.expectEqual(cut != end, o.restored.lost_end);
        // One more batch, which says so.
        try testing.expectEqual(end + @as(u64, if (cut == end) 0 else wal.batch_header + 1), now.len);
        if (cut == end) continue;
        const aside = try s.bytes("raft.log.damaged-0");
        defer gpa.free(aside);
        try testing.expectEqualStrings(whole[@intCast(end)..cut], aside);
        const p = try s.child("raft.log.damaged-0");
        defer gpa.free(p);
        _ = std.c.unlink(p);
    }
}

test "a log damaged anywhere but in its last batch is not used, and stays as it is" {
    const s = try Scratch.init();
    defer s.deinit();
    const ends = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    for (0..whole.len) |at| {
        const bad = try gpa.dupe(u8, whole);
        defer gpa.free(bad);
        bad[at] ^= 0x10;
        try s.put("raft.log", bad);
        var o: Opened = undefined;
        if (at < ends[1]) {
            try testing.expectError(if (at < wal.header_size) error.NotALog else error.DamagedLog, o.open(s.path, false));
            const now = try s.bytes("raft.log");
            defer gpa.free(now);
            try testing.expectEqualStrings(bad, now);
            continue;
        }
        // The last one can't be told from one that a crash cut short.
        try o.open(s.path, false);
        defer o.close();
        try expectState(o.restored, 2);
        const p = try s.child("raft.log.damaged-0");
        defer gpa.free(p);
        _ = std.c.unlink(p);
    }
}

test "wherever a start ends early, the next one knows that the end was lost" {
    const s = try Scratch.init();
    defer s.deinit();
    _ = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    // Ends at its `left`th change of the file.
    const Early = struct {
        inner: wal.File,
        left: usize,

        const Early = @This();
        fn of(ctx: *anyopaque) !*Early {
            const self: *Early = @ptrCast(@alignCast(ctx));
            if (self.left == 0) return error.Early;
            self.left -= 1;
            return self;
        }
        fn file(self: *Early) wal.File {
            return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
        }
        fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
            const self: *Early = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.read(self.inner.ctx, at, into);
        }
        fn size(ctx: *anyopaque) !u64 {
            const self: *Early = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.size(self.inner.ctx);
        }
        fn write(ctx: *anyopaque, at: u64, b: []const u8) !void {
            const self = try of(ctx);
            return self.inner.vtable.write(self.inner.ctx, at, b);
        }
        fn sync(ctx: *anyopaque) !void {
            _ = try of(ctx);
        }
        fn cut(ctx: *anyopaque, to: u64) !void {
            const self = try of(ctx);
            return self.inner.vtable.cut(self.inner.ctx, to);
        }
        fn aside(ctx: *anyopaque, _: u64, _: u64) !void {
            _ = try of(ctx);
        }
    };
    for (0..10) |left| {
        try s.put("raft.log", whole[0 .. whole.len - 1]);
        {
            var dir = try disk.Dir.open(s.path, false, 1, &three, @splat(7));
            defer dir.close();
            var early: Early = .{ .inner = dir.file(), .left = left };
            var restored: raft.Raft.Restored = .{};
            if (wal.Log.open(gpa, early.file(), 1, &three, &restored)) |log| {
                var l = log;
                l.deinit();
                for (restored.log.items) |e| gpa.free(e.data);
                restored.log.deinit(gpa);
                try testing.expect(left > 5);
            } else |err| try testing.expectEqual(error.Early, err);
        }
        var o: Opened = undefined;
        try o.open(s.path, false);
        defer o.close();
        try expectState(o.restored, 2);
        try testing.expect(o.restored.lost_end);
        const p = try s.child("raft.log.damaged-0");
        defer gpa.free(p);
        _ = std.c.unlink(p);
    }
}

test "after a cut the log goes on" {
    const s = try Scratch.init();
    defer s.deinit();
    const ends = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    try s.put("raft.log", whole[0 .. whole.len - 1]);
    var o: Opened = undefined;
    try o.open(s.path, false);
    var st = o.log.storage();
    try testing.expect(o.log.size > ends[1]);
    try st.vtable.state(st.ctx, 5, null);
    try st.vtable.sync(st.ctx);
    o.close();
    try o.open(s.path, false);
    try expectState(o.restored, 3);
    try testing.expectEqual(0, o.log.set_aside);
    // Still true at the next start, until there is something new.
    try testing.expect(o.restored.lost_end);
    st = o.log.storage();
    try st.vtable.append(st.ctx, 4, &.{.{ .term = 5, .kind = .noop, .data = "" }});
    try st.vtable.sync(st.ctx);
    o.close();
    try o.open(s.path, false);
    defer o.close();
    try testing.expect(!o.restored.lost_end);
}

/// Counts what is asked of a file.
const Counted = struct {
    file: wal.File,
    syncs: usize = 0,
    reads_since: usize = 0,
    bytes: usize = 0,

    fn of(ctx: *anyopaque) *Counted {
        return @ptrCast(@alignCast(ctx));
    }
    fn counted(self: *Counted) wal.File {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
    }
    fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
        of(ctx).reads_since += 1;
        of(ctx).bytes += into.len;
        return of(ctx).file.vtable.read(of(ctx).file.ctx, at, into);
    }
    fn write(ctx: *anyopaque, at: u64, b: []const u8) !void {
        return of(ctx).file.vtable.write(of(ctx).file.ctx, at, b);
    }
    fn sync(ctx: *anyopaque) !void {
        of(ctx).syncs += 1;
        of(ctx).reads_since = 0;
        return of(ctx).file.vtable.sync(of(ctx).file.ctx);
    }
    fn size(ctx: *anyopaque) !u64 {
        return of(ctx).file.vtable.size(of(ctx).file.ctx);
    }
    fn cut(ctx: *anyopaque, to: u64) !void {
        return of(ctx).file.vtable.cut(of(ctx).file.ctx, to);
    }
    fn aside(ctx: *anyopaque, from: u64, n: u64) !void {
        return of(ctx).file.vtable.aside(of(ctx).file.ctx, from, n);
    }
};

test "what a start reads is made durable before it is used" {
    // The last batch may have been read from memory of the system that a crash takes away.
    const s = try Scratch.init();
    defer s.deinit();
    _ = try sample(s);
    var dir = try disk.Dir.open(s.path, false, 1, &three, @splat(7));
    defer dir.close();
    var file: Counted = .{ .file = dir.file() };
    var restored: raft.Raft.Restored = .{};
    var log = try wal.Log.open(gpa, file.counted(), 1, &three, &restored);
    defer log.deinit();
    defer {
        for (restored.log.items) |e| gpa.free(e.data);
        restored.log.deinit(gpa);
    }
    try testing.expect(file.syncs > 0);
}

test "a start writes the last batch again, and only then believes it" {
    const s = try Scratch.init();
    defer s.deinit();
    const ends = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    var dir = try disk.Dir.open(s.path, false, 1, &three, @splat(7));
    defer dir.close();
    const Forgets = struct {
        inner: wal.File,
        at: ?u64 = null,
        written: [200]u8 = undefined,
        len: usize = 0,
        synced: bool = false,
        fail: enum { nothing, write, sync } = .nothing,

        const Forgets = @This();
        fn of(ctx: *anyopaque) *Forgets {
            return @ptrCast(@alignCast(ctx));
        }
        fn file(self: *Forgets) wal.File {
            return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
        }
        fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
            return of(ctx).inner.vtable.read(of(ctx).inner.ctx, at, into);
        }
        fn write(ctx: *anyopaque, at: u64, b: []const u8) !void {
            const self = of(ctx);
            if (self.fail == .write) return error.Broken;
            self.at = at;
            self.len = b.len;
            @memcpy(self.written[0..b.len], b);
        }
        fn sync(ctx: *anyopaque) !void {
            if (of(ctx).fail == .sync) return error.Broken;
            of(ctx).synced = of(ctx).at != null;
        }
        fn size(ctx: *anyopaque) !u64 {
            return of(ctx).inner.vtable.size(of(ctx).inner.ctx);
        }
        fn cut(_: *anyopaque, _: u64) !void {
            return error.Unexpected;
        }
        fn aside(_: *anyopaque, _: u64, _: u64) !void {
            return error.Unexpected;
        }
    };
    var f: Forgets = .{ .inner = dir.file() };
    var restored: raft.Raft.Restored = .{};
    var log = try wal.Log.open(gpa, f.file(), 1, &three, &restored);
    log.deinit();
    for (restored.log.items) |e| gpa.free(e.data);
    restored.log.deinit(gpa);
    try testing.expectEqual(ends[1], f.at.?);
    try testing.expectEqualStrings(whole[@intCast(ends[1])..], f.written[0..f.len]);
    try testing.expect(f.synced);
    restored = .{};
    f.fail = .write;
    try testing.expectError(error.Broken, wal.Log.open(gpa, f.file(), 1, &three, &restored));
    f.fail = .sync;
    try testing.expectError(error.Broken, wal.Log.open(gpa, f.file(), 1, &three, &restored));
}

test "a start with a torn batch is short, whatever is in the batch" {
    const s = try Scratch.init();
    defer s.deinit();
    var o: Opened = undefined;
    try o.open(s.path, true);
    // Headers of batches, each with a megabyte to follow, as far as somebody can make them who sends a value.
    const value = try gpa.alloc(u8, 2 << 20);
    defer gpa.free(value);
    var i: usize = 0;
    while (i + 24 <= value.len) : (i += 24) {
        value[i..][0..4].* = .{ 0xb7, 'l', 'o', 'g' };
        std.mem.writeInt(u32, value[i + 4 ..][0..4], 1 << 20, .little);
        std.mem.writeInt(u64, value[i + 8 ..][0..8], 1, .little);
        std.mem.writeInt(u64, value[i + 16 ..][0..8], i, .little);
    }
    const st = o.log.storage();
    try st.vtable.append(st.ctx, 1, &.{.{ .term = 1, .kind = .command, .data = value }});
    try st.vtable.sync(st.ctx);
    o.close();
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    try s.put("raft.log", whole[0 .. whole.len - 1]);
    var dir = try disk.Dir.open(s.path, false, 1, &three, @splat(7));
    defer dir.close();
    var file: Counted = .{ .file = dir.file() };
    var restored: raft.Raft.Restored = .{};
    var log = try wal.Log.open(gpa, file.counted(), 1, &three, &restored);
    defer log.deinit();
    try testing.expectEqual(0, restored.log.items.len);
    try testing.expect(file.bytes < 10 * whole.len);
}

test "a damaged end that can't be kept leaves nothing behind, and the log as it was" {
    const s = try Scratch.init();
    defer s.deinit();
    const ends = try sample(s);
    const good: usize = @intCast(ends[2]);
    // More of it than of the log, so that there is room to write in the log and none for the copy.
    const whole = try gpa.alloc(u8, 5000);
    defer gpa.free(whole);
    @memset(whole, 'x');
    {
        const b = try s.bytes("raft.log");
        defer gpa.free(b);
        @memcpy(whole[0..b.len], b);
    }
    try s.put("raft.log", whole);
    var before: std.c.rlimit = undefined;
    try testing.expectEqual(0, std.c.getrlimit(.FSIZE, &before));
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.XFSZ, &ignore, &old);
    defer std.posix.sigaction(.XFSZ, &old, null);
    var none = before;
    none.cur = good + 100;
    var o: Opened = undefined;
    for (0..3) |_| {
        try testing.expectEqual(0, std.c.setrlimit(.FSIZE, &none));
        const r = o.open(s.path, false);
        try testing.expectEqual(0, std.c.setrlimit(.FSIZE, &before));
        try testing.expectError(error.CannotWrite, r);
        try testing.expectError(error.NotThere, s.bytes("raft.log.damaged.new"));
        try testing.expectError(error.NotThere, s.bytes("raft.log.damaged-0"));
        const now = try s.bytes("raft.log");
        defer gpa.free(now);
        try testing.expectEqualStrings(whole, now);
    }
    try o.open(s.path, false);
    defer o.close();
    try expectState(o.restored, 3);
    gpa.free(try s.bytes("raft.log.damaged-0"));
}

test "a follower that lost the end of its log gets it again" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const term = try b.lead();
    for (0..5) |_| _ = try b.r.propose("x");
    try b.flush();
    const all = b.r.lastIndex();
    for ([_]u64{ 2, 3 }) |id| try b.hear(id, term, .{ .append_answer = .{ .ok = true, .match = all, .round = 0 } });
    try b.flush();
    const commit = b.r.commit;
    try testing.expectEqual(all, commit);
    // Told of its loss, the leader asks for what is before, and no more often than it is answered.
    try b.hear(2, term, .{ .append_answer = .{ .ok = false, .match = all - 1, .round = 0 } });
    try testing.expectEqual(2, b.r.lost_by.?);
    var again: usize = 0;
    for (b.sent.items) |m| if (m.to == 2) {
        again += 1;
        try testing.expectEqual(all - 1, m.body.append.prev_index);
        try testing.expectEqual(1, m.body.append.entries.len);
        try testing.expectEqual(0, m.body.append.confirmed);
    };
    try testing.expectEqual(1, again);
    try testing.expectEqual(commit, b.r.commit);
}

test "an older copy of a log is refused where it shows" {
    for ([_]bool{ true, false }) |damaged| {
        var log: std.ArrayListUnmanaged(raft.Entry) = .empty;
        try log.append(gpa, .{ .term = 1, .kind = .noop, .data = try gpa.dupe(u8, "") });
        var b: Bench = undefined;
        try b.init(.{ .term = 1, .log = log, .lost_end = damaged });
        defer b.deinit();
        const heartbeat: raft.Message.Append = .{ .prev_index = 2, .prev_term = 1, .commit = 0, .round = 0, .confirmed = 2, .entries = &.{} };
        const r = b.hear(2, 1, .{ .append = heartbeat });
        if (damaged) {
            // A crash or a bad sector took the last write; that the others have.
            try r;
            try testing.expect(!b.sent.items[b.sent.items.len - 1].body.append_answer.ok);
        } else {
            try testing.expectError(error.StorageFailed, r);
            try testing.expectEqual(error.OlderLog, b.r.reason.?);
            try testing.expectError(error.StorageFailed, b.flush());
            try testing.expectEqual(0, b.sent.items.len);
        }
    }
}

test "a log belongs to one node of one cluster, and to one process" {
    const s = try Scratch.init();
    defer s.deinit();
    var o: Opened = undefined;
    try testing.expectError(error.NoLog, o.open(s.path, false));
    try o.open(s.path, true);
    try testing.expectError(error.InUse, disk.Dir.open(s.path, false, 1, &three, @splat(7)));
    var none: raft.Raft.Restored = .{};
    try testing.expectError(error.OtherNode, wal.Log.open(gpa, o.dir.file(), 2, &three, &none));
    try testing.expectError(error.OtherMembers, wal.Log.open(gpa, o.dir.file(), 1, &.{ 1, 2 }, &none));
    try testing.expectError(error.OtherMembers, wal.Log.open(gpa, o.dir.file(), 1, &.{ 1, 2, 4 }, &none));
    var same = try wal.Log.open(gpa, o.dir.file(), 1, &.{ 3, 1, 2 }, &none);
    same.deinit();
    // The header as the version before this one made it.
    var h: [wal.header_size]u8 = undefined;
    try o.dir.file().vtable.read(o.dir.file().ctx, 0, &h);
    const right = h;
    h[7] = '1';
    std.mem.writeInt(u32, h[40..44], std.hash.Crc32.hash(h[0..40]), .little);
    try o.dir.file().vtable.write(o.dir.file().ctx, 0, &h);
    try testing.expectError(error.OtherVersion, wal.Log.open(gpa, o.dir.file(), 1, &three, &none));
    try o.dir.file().vtable.write(o.dir.file().ctx, 0, &right);
    o.close();
    // With `create` a log that is there is never written over.
    try testing.expectError(error.LogExists, o.open(s.path, true));
    try o.open(s.path, false);
    o.close();
}

test "a value that looks like the end of a log" {
    const s = try Scratch.init();
    defer s.deinit();
    _ = try sample(s);
    const whole = try s.bytes("raft.log");
    defer gpa.free(whole);
    // The batches of another log as a value in the last one, which is then cut.
    const t = try Scratch.init();
    defer t.deinit();
    var o: Opened = undefined;
    o.dir = try .open(t.path, true, 1, &three, @splat(9));
    o.restored = .{};
    o.log = try .open(gpa, o.dir.file(), 1, &three, &o.restored);
    const st = o.log.storage();
    try st.vtable.append(st.ctx, 1, &.{.{ .term = 1, .kind = .command, .data = whole }});
    try st.vtable.sync(st.ctx);
    o.close();
    const full = try t.bytes("raft.log");
    defer gpa.free(full);
    try t.put("raft.log", full[0 .. full.len - 1]);
    try o.open(t.path, false);
    defer o.close();
    try testing.expectEqual(0, o.restored.log.items.len);
}

// ---- requests ----

fn encoded(r: kv.Request, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try r.encode(&w);
    return w.buffered();
}

test "requests cut or changed anywhere are refused or are others" {
    const all = [_]kv.Request{
        .{ .op = .open },
        .{ .session = 1, .number = 2, .op = .{ .set = .{ .ttl_ms = 5, .key = "key", .value = "" } } },
        .{ .session = 1, .number = 2, .op = .{ .delete = .{ .key = "key" } } },
        .{ .session = 1, .number = 2, .op = .{ .cas = .{ .version = 9, .key = "key", .value = "" } } },
        .{ .op = .{ .get = .{ .key = "key" } } },
        .{ .op = .{ .list = .{ .limit = 5, .prefix = "k", .after = "ka" } } },
    };
    var buf: [100]u8 = undefined;
    for (all) |r| {
        const b = try encoded(r, &buf);
        try testing.expectEqualDeep(r, try kv.Request.decode(b));
        for (0..b.len) |n| try testing.expectError(error.Invalid, kv.Request.decode(b[0..n]));
        // Values go to the end; behind anything else there is nothing.
        if (r.op != .set and r.op != .cas) {
            buf[b.len] = 0;
            try testing.expectError(error.Invalid, kv.Request.decode(buf[0 .. b.len + 1]));
        }
        for (0..b.len) |at| {
            var bad: [100]u8 = undefined;
            @memcpy(bad[0..b.len], b);
            for ([_]u8{ 0xff, 0x80, 0 }) |x| {
                bad[at] = x;
                _ = kv.Request.decode(bad[0..b.len]) catch continue;
            }
        }
    }
    var long: [kv.max_value + 100]u8 = @splat('v');
    var big: [kv.max_value + 200]u8 = undefined;
    _ = try kv.Request.decode(try encoded(.{ .op = .{ .set = .{ .key = "k", .value = long[0..kv.max_value] } } }, &big));
    for ([_]kv.Request.Op{
        .{ .set = .{ .key = "k", .value = long[0 .. kv.max_value + 1] } },
        .{ .set = .{ .key = "", .value = "" } },
        .{ .get = .{ .key = long[0 .. kv.max_key + 1] } },
    }) |op| try testing.expectError(error.Invalid, kv.Request.decode(try encoded(.{ .op = op }, &big)));
}

const Keep = struct {
    store: kv.Store,
    index: u64 = 0,

    fn at(k: *Keep, ms: u64, r: kv.Request) !kv.Result {
        var buf: [300]u8 = undefined;
        std.mem.writeInt(u64, buf[0..8], ms, .little);
        const b = try encoded(r, buf[8..]);
        k.index += 1;
        return k.store.apply(k.index, buf[0 .. 8 + b.len]);
    }
};

test "a request sent twice is carried out once" {
    var k: Keep = .{ .store = .init(gpa, 1) };
    defer k.store.deinit();
    const s = (try k.at(0, .{ .op = .open })).version;
    const set: kv.Request = .{ .session = s, .number = 1, .op = .{ .set = .{ .key = "a", .value = "1" } } };
    const cas: kv.Request = .{ .session = s, .number = 2, .op = .{ .cas = .{ .version = 2, .key = "a", .value = "2" } } };
    try testing.expectEqual(kv.Result{ .status = .ok, .version = 2 }, try k.at(0, set));
    try testing.expectEqual(kv.Result{ .status = .ok, .version = 2 }, try k.at(0, set));
    try testing.expectEqual(kv.Result{ .status = .ok, .version = 4 }, try k.at(0, cas));
    try testing.expectEqual(kv.Result{ .status = .ok, .version = 4 }, try k.at(0, cas));
    try testing.expectEqual(.old, (try k.at(0, set)).status);
    try testing.expectEqualStrings("2", k.store.find("a").?.value);
    var other = set;
    other.session = 99;
    try testing.expectEqual(.session, (try k.at(0, other)).status);
    other = set;
    other.number = 0;
    try testing.expectEqual(.old, (try k.at(0, other)).status);
}

test "the session unused for longest is forgotten" {
    var k: Keep = .{ .store = .init(gpa, 1) };
    defer k.store.deinit();
    for (0..kv.max_sessions) |_| _ = try k.at(0, .{ .op = .open });
    const set: kv.Request.Op = .{ .set = .{ .key = "a", .value = "1" } };
    try testing.expectEqual(.ok, (try k.at(0, .{ .session = 1, .number = 1, .op = set })).status);
    _ = try k.at(0, .{ .op = .open });
    try testing.expectEqual(kv.max_sessions, k.store.sessions.count());
    try testing.expectEqual(.ok, (try k.at(0, .{ .session = 1, .number = 2, .op = set })).status);
    try testing.expectEqual(.session, (try k.at(0, .{ .session = 2, .number = 1, .op = set })).status);
}

test "keys end by the time in the log, which never goes back" {
    var k: Keep = .{ .store = .init(gpa, 1) };
    defer k.store.deinit();
    const s = (try k.at(1000, .{ .op = .open })).version;
    _ = try k.at(1000, .{ .session = s, .number = 1, .op = .{ .set = .{ .key = "a", .value = "1", .ttl_ms = 100 } } });
    _ = try k.at(1000, .{ .session = s, .number = 2, .op = .{ .set = .{ .key = "b", .value = "1", .ttl_ms = std.math.maxInt(u64) } } });
    _ = try k.at(1099, .{ .op = .clock });
    try testing.expect(k.store.find("a") != null);
    try testing.expect(!k.store.isLate(1099));
    try testing.expect(k.store.isLate(1100));
    _ = try k.at(1100, .{ .op = .clock });
    try testing.expect(k.store.find("a") == null);
    try testing.expect(k.store.find("b") != null);
    _ = try k.at(5, .{ .session = s, .number = 3, .op = .{ .set = .{ .key = "a", .value = "2", .ttl_ms = 100 } } });
    try testing.expectEqual(1200, k.store.find("a").?.ends);
    // Set again without an end, it stays.
    _ = try k.at(5, .{ .session = s, .number = 4, .op = .{ .set = .{ .key = "a", .value = "3" } } });
    _ = try k.at(1 << 60, .{ .op = .clock });
    try testing.expectEqualStrings("3", k.store.find("a").?.value);
}

/// A replica on a `Bench`'s storage, which leads.
const Lead = struct {
    b: Bench,
    r: replica.Replica,
    replies: std.ArrayListUnmanaged(struct { to: u64, status: kv.Status, version: u64, bytes: usize }) = .empty,
    term: raft.Term = 0,
    wall: u64 = 1_000_000,

    fn init(self: *Lead, max_log: usize) !void {
        self.* = .{ .b = .{ .r = undefined, .arena = .init(gpa) }, .r = undefined };
        self.r = try .init(gpa, .{ .id = 1, .nodes = &.{ 1, 2, 3 }, .seed = 1, .max_log_bytes = max_log }, .{ .ctx = &self.b, .vtable = &.{ .state = Bench.state, .append = Bench.append, .sync = Bench.sync } }, .{}, 0);
        self.r.raft.wall_ms = self.wall;
        try self.r.raft.tick(5000);
        for ([_]bool{ true, false }) |pre| {
            self.term = self.r.raft.term + @intFromBool(pre);
            try self.hear(.{ .vote_answer = .{ .granted = true, .pre = pre } });
        }
        try testing.expectEqual(.leader, self.r.raft.role);
        try self.agree();
    }
    fn deinit(self: *Lead) void {
        self.replies.deinit(gpa);
        self.r.deinit();
        self.b.sent.deinit(gpa);
        self.b.arena.deinit();
    }
    fn flush(self: *Lead) !void {
        self.b.sent.clearRetainingCapacity();
        try self.r.flush(.{ .ctx = &self.b, .send = Bench.send }, .{ .ctx = self, .reply = reply });
    }
    fn hear(self: *Lead, body: raft.Message.Body) !void {
        try self.r.step(.{ .from = 2, .to = 1, .term = self.term, .body = body });
        try self.flush();
    }
    /// Node 2 has it all.
    fn agree(self: *Lead) !void {
        try self.flush();
        try self.hear(.{ .append_answer = .{ .ok = true, .match = self.r.raft.lastIndex(), .round = self.r.raft.round, .wall_ms = self.wall } });
    }
    fn ask(self: *Lead, to: u64, q: kv.Request) !void {
        var buf: [300]u8 = undefined;
        try self.r.request(to, try encoded(q, &buf), self.wall, .{ .ctx = self, .reply = reply });
    }
    fn reply(ctx: *anyopaque, to: replica.Token, r: replica.Reply) void {
        const self: *Lead = @ptrCast(@alignCast(ctx));
        const n = switch (r.body) {
            .none => 0,
            .value, .keys => |b| b.len,
        };
        self.replies.append(gpa, .{ .to = to, .status = r.status, .version = r.version, .bytes = n }) catch {};
    }
    fn last(self: *Lead, to: u64) ?kv.Status {
        var i = self.replies.items.len;
        while (i > 0) {
            i -= 1;
            if (self.replies.items[i].to == to) return self.replies.items[i].status;
        }
        return null;
    }
};

test "a write sent again is one entry, and is answered from a full log" {
    var l: Lead = undefined;
    try l.init(400);
    defer l.deinit();
    try l.ask(1, .{ .op = .open });
    try l.agree();
    const session = l.replies.items[0].version;
    const q: kv.Request = .{ .session = session, .number = 1, .op = .{ .set = .{ .key = "a", .value = "1" } } };
    try l.ask(2, q);
    const entries = l.r.raft.lastIndex();
    try l.ask(3, q);
    try testing.expectEqual(entries, l.r.raft.lastIndex());
    try testing.expectEqual(.unknown, l.last(2).?);
    // Full, while what is in the log isn't known to be carried out.
    var filler = q;
    filler.op.set.value = &@as([200]u8, @splat('x'));
    filler.number = 2;
    try l.ask(4, filler);
    try testing.expectEqual(.busy, l.last(4).?);
    try l.agree();
    try testing.expectEqual(.ok, l.last(3).?);
    try l.ask(5, filler);
    try testing.expectEqual(.full, l.last(5).?);
    try l.ask(6, q);
    try testing.expectEqual(.ok, l.last(6).?);
}

test "a write whose place another took is not said to be done" {
    var l: Lead = undefined;
    try l.init(1 << 20);
    defer l.deinit();
    try l.ask(1, .{ .op = .open });
    const index = l.r.raft.lastIndex();
    var buf: [60]u8 = @splat(0);
    const open = try encoded(.{ .op = .open }, buf[8..]);
    // Another leader's entry at this index, and that it is committed, before there was a flush.
    try l.r.step(.{ .from = 2, .to = 1, .term = l.term + 1, .body = .{ .append = .{ .prev_index = index - 1, .prev_term = l.term, .commit = index, .round = 0, .entries = &.{.{ .term = l.term + 1, .kind = .command, .data = buf[0 .. 8 + open.len] }} } } });
    try l.flush();
    try testing.expectEqual(index, l.r.store.applied);
    try testing.expectEqual(.unknown, l.last(1).?);
}

test "one clock that jumps doesn't move the time" {
    const year = 365 * 24 * 3600 * 1000;
    var l: Lead = undefined;
    try l.init(1 << 20);
    defer l.deinit();
    const r = &l.r.raft;
    const right = l.wall;
    try testing.expectEqual(right, r.clusterTime().?);
    // The leader's own, with one other known and with both.
    for (0..2) |both| {
        if (both == 1) try l.r.step(.{ .from = 3, .to = 1, .term = l.term, .body = .{ .append_answer = .{ .ok = true, .match = 1, .round = 0, .wall_ms = right + 100 } } });
        r.wall_ms = right + year;
        try testing.expect(r.clusterTime().? <= right + 5100);
        r.wall_ms = right;
        try testing.expectEqual(right, r.clusterTime().?);
    }
    r.wall_ms = 5;
    try testing.expectEqual(right - 5000, r.clusterTime().?);
    r.wall_ms = right;
    // Another's.
    try l.r.step(.{ .from = 3, .to = 1, .term = l.term, .body = .{ .append_answer = .{ .ok = true, .match = 1, .round = 0, .wall_ms = right + year } } });
    try testing.expectEqual(right, r.clusterTime().?);
}

test "an entry that this version can't read is not taken" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var r: replica.Replica = try .init(gpa, .{ .id = 1, .nodes = &.{ 1, 2, 3 }, .seed = 1 }, .{ .ctx = &b, .vtable = &.{ .state = Bench.state, .append = Bench.append, .sync = Bench.sync } }, .{}, 0);
    defer r.deinit();
    var buf: [60]u8 = @splat(0);
    const get = try encoded(.{ .op = .{ .get = .{ .key = "a" } } }, buf[8..]);
    for ([_][]const u8{ "?", "12345678", "12345678\x63", buf[0 .. 8 + get.len] }, 1..) |data, n| {
        try r.step(.{ .from = 2, .to = 1, .term = 1, .body = .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 0, .entries = &.{.{ .term = 1, .kind = .command, .data = data }} } } });
        try testing.expectEqual(n, r.unreadable);
        try testing.expectEqual(0, r.raft.lastIndex());
    }
}

test "long lists are answered in more than one turn" {
    var l: Lead = undefined;
    try l.init(1 << 30);
    defer l.deinit();
    var key: [kv.max_key]u8 = @splat('k');
    for (0..400) |i| {
        std.mem.writeInt(u32, key[0..4], @intCast(i), .big);
        _ = try l.r.store.put(1, &key, "", 0);
    }
    for (0..5) |i| try l.ask(100 + i, .{ .op = .{ .list = .{ .limit = 1000, .prefix = "" } } });
    try l.ask(200, .{ .op = .{ .get = .{ .key = "b" } } });
    try l.agree();
    try testing.expect(l.r.more);
    try testing.expectEqual(.not_found, l.last(200).?);
    try testing.expect(l.last(100) != null and l.last(104) == null);
    for (0..5) |_| try l.flush();
    try testing.expect(!l.r.more);
    for (0..5) |i| try testing.expectEqual(.ok, l.last(100 + i).?);
}

test "what is on a slow way is not sent again, and is a sign of life" {
    var l: Lead = undefined;
    try l.init(1 << 20);
    defer l.deinit();
    const r = &l.r.raft;
    try l.ask(1, .{ .op = .open });
    try l.flush();
    const entriesTo2 = struct {
        fn f(x: *Lead) usize {
            var n: usize = 0;
            for (x.b.sent.items) |m| if (m.to == 2) {
                n += m.body.append.entries.len;
            };
            return n;
        }
    }.f;
    try testing.expectEqual(1, entriesTo2(&l));
    // Heartbeats go on. While node 2 says that it reads, it isn't given up, however long that takes.
    for (0..50) |_| {
        try r.tick(r.now + 100);
        try l.flush();
        try testing.expect(l.b.sent.items.len > 0);
        try testing.expectEqual(0, entriesTo2(&l));
        try l.hear(.receiving);
    }
    try testing.expectEqual(.leader, r.role);
    // Silence for the time of an election: then it was lost.
    var again: usize = 0;
    for (0..9) |_| {
        try r.tick(r.now + 100);
        try l.flush();
        again += entriesTo2(&l);
    }
    try testing.expectEqual(0, again);
    try l.hear(.{ .append_answer = .{ .ok = true, .match = 1, .round = r.round, .wall_ms = l.wall } });
    try r.tick(r.now + 100);
    try l.flush();
    try testing.expectEqual(1, entriesTo2(&l));
    // A new connection: at once.
    r.reconnected(2);
    try l.flush();
    try testing.expectEqual(1, entriesTo2(&l));
}

test "who still reads a long message of its leader doesn't stand for election" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.hear(2, 1, .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 0, .entries = &.{} } });
    var said: usize = 0;
    for (0..100) |_| {
        try b.r.receiving(2);
        // Of others nothing follows from it.
        try b.r.receiving(3);
        try b.r.tick(b.r.now + 50);
        try b.flush();
        for (b.sent.items) |m| said += @intFromBool(m.body == .receiving and m.to == 2);
        try testing.expectEqual(.follower, b.r.role);
    }
    try testing.expect(said >= 49 and said <= 51);
    for (0..41) |_| {
        try b.r.receiving(3);
        try b.r.tick(b.r.now + 50);
    }
    try testing.expectEqual(.candidate, b.r.role);
}

test "messages of peers cut or changed anywhere" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_]raft.Message.Body{
        voteFor(1, 2),
        .{ .vote_answer = .{ .granted = true, .pre = false } },
        .{ .append_answer = .{ .ok = true, .match = 7, .round = 8, .wall_ms = 9 } },
        .receiving,
        .{ .append = .{ .prev_index = 1, .prev_term = 2, .commit = 3, .round = 4, .entries = &.{ .{ .term = 1, .kind = .noop, .data = "" }, .{ .term = 2, .kind = .command, .data = "data" } } } },
    };
    for (all) |body| {
        const m: raft.Message = .{ .from = 1, .to = 2, .term = 3, .body = body };
        var out: std.Io.Writer.Allocating = .init(a);
        try wire.encode(m, &out.writer);
        const b = out.written();
        try testing.expectEqualDeep(m, try wire.decode(a, b));
        for (0..b.len) |n| try testing.expectError(error.Invalid, wire.decode(a, b[0..n]));
        for (0..b.len) |at| {
            const bad = try a.dupe(u8, b);
            bad[at] = 0xff;
            _ = wire.decode(a, bad) catch continue;
        }
    }
    const r: replica.Reply = .{ .status = .ok, .version = 1, .index = 2, .leader = 3, .body = .{ .value = "v" } };
    var out: std.Io.Writer.Allocating = .init(a);
    try wire.encodeReply(r, &out.writer);
    try testing.expectEqualDeep(r, try wire.decodeReply(out.written()));
    for (0..out.written().len - 1) |n| try testing.expectError(error.Invalid, wire.decodeReply(out.written()[0..n]));
}

// ---- connections ----

const Pair = struct {
    caller: secure.Channel,
    answerer: secure.Channel,
    out: std.ArrayListUnmanaged(u8) = .empty,

    fn init(theirs: secure.Key) !Pair {
        const a: secure.Secret = try .from(@splat(1));
        const b: secure.Secret = try .from(@splat(2));
        const ha = (secure.Hello{ .role = .peer, .id = 1, .public = a.public }).bytes();
        const hb = (secure.Hello{ .role = .peer, .id = 2, .public = b.public }).bytes();
        return .{ .caller = try .init(@splat(5), a, &ha, &hb, true), .answerer = try .init(theirs, b, &ha, &hb, false) };
    }
};

test "a frame is read once, whole, in order, and only with the key" {
    var p: Pair = try .init(@splat(5));
    defer p.out.deinit(gpa);
    try p.caller.seal(gpa, &p.out, &.{ "one", " and more" });
    const first = p.out.items.len;
    try p.caller.seal(gpa, &p.out, &.{"two"});
    for (0..first) |n| {
        const part = try gpa.dupe(u8, p.out.items[0..n]);
        defer gpa.free(part);
        try testing.expectEqual(null, try p.answerer.open(part, 100));
    }
    for (0..first) |at| {
        const bad = try gpa.dupe(u8, p.out.items);
        defer gpa.free(bad);
        bad[at] ^= 1;
        var x = p.answerer;
        if (x.open(bad, 40)) |o| try testing.expectEqual(null, o) else |_| {}
    }
    const again = try gpa.dupe(u8, p.out.items[0..first]);
    defer gpa.free(again);
    var early = p.answerer;
    const second = try gpa.dupe(u8, p.out.items[first..]);
    defer gpa.free(second);
    try testing.expectError(error.Forged, early.open(second, 100));
    const o = (try p.answerer.open(p.out.items, 100)).?;
    try testing.expectEqualStrings("one and more", o.message);
    try testing.expectError(error.Forged, p.answerer.open(again, 100));
    // Not what oneself has said, either.
    var mirror = p.caller;
    mirror.in_count = 0;
    const own = try gpa.dupe(u8, p.out.items[first..]);
    defer gpa.free(own);
    mirror.in_count = 1;
    try testing.expectError(error.Forged, mirror.open(own, 100));
    try testing.expectError(error.TooLarge, p.answerer.open(p.out.items[first..], 2));

    var stranger: Pair = try .init(@splat(6));
    defer stranger.out.deinit(gpa);
    try stranger.caller.seal(gpa, &stranger.out, &.{"one"});
    try testing.expectError(error.Forged, stranger.answerer.open(stranger.out.items, 100));
    // A public key for which every secret gives the same.
    var h = (secure.Hello{ .role = .peer, .id = 1, .public = @splat(0) }).bytes();
    try testing.expectError(error.IdentityElement, secure.Channel.init(@splat(5), try .from(@splat(2)), &h, &h, false));
}

test "the same bytes as another implementation" {
    // From `tools/other_client.py vector`, which uses Python's `cryptography`.
    var p: Pair = try .init(@splat(5));
    defer p.out.deinit(gpa);
    const a: secure.Secret = try .from(@splat(1));
    try expectHex("4b564e4554303031010100000000000000a4e09292b651c278b9772c569f5fa9bb13d906b46ab68c9df9dc2b4409f8a209", &(secure.Hello{ .role = .peer, .id = 1, .public = a.public }).bytes());
    try p.caller.seal(gpa, &p.out, &.{ "o", "ne" });
    try p.caller.seal(gpa, &p.out, &.{"two"});
    try p.answerer.seal(gpa, &p.out, &.{});
    try expectHex("13000000bc51c66dfc12713da28e04b253f7f72e86dfa8" ++ "1300000056de4486269ce6c4c41739eda2a184a5f01389" ++ "100000002a3c265751cda8ce03302571b445619b", p.out.items);
    try expectHex("bf48e8523acb50185ce60cb73eb025583181fddab47a290487f55d0ee0442767", &try secure.keyFrom("01234567890123456789012345678901"));
}

fn expectHex(comptime hex: []const u8, got: []const u8) !void {
    var want: [hex.len / 2]u8 = undefined;
    try testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&want, hex), got);
}

test "keys and addresses as people write them" {
    try testing.expectError(error.KeyTooShort, secure.keyFrom("0123456789012345678901234567890\n"));
    try testing.expectEqual(try secure.keyFrom("01234567890123456789012345678901"), try secure.keyFrom(" 01234567890123456789012345678901\r\n"));
    try testing.expectEqual(net.Address{ .ip = .{ 127, 0, 0, 1 }, .port = 80 }, try net.Address.parse("127.0.0.1:80"));
    for ([_][]const u8{ "", ":1", "1.2.3:4", "1.2.3.4.5:6", "1.2.3.4", "1.2.3.256:1", "1.2.3.4:65536", "1.2.3.04:1", "+1.2.3.4:1", "1.2.3.4:1_0", "::1:1", "localhost:1" }) |bad|
        try testing.expectError(error.InvalidAddress, net.Address.parse(bad));
}

const Cluster = struct {
    nodes: [3]*node.Node = undefined,
    threads: [3]?std.Thread = @splat(null),
    dirs: [3]Scratch = undefined,
    peers: [3]node.Peer = undefined,
    const peer_key: secure.Key = @splat(3);
    const client_key: secure.Key = @splat(4);

    fn start(self: *Cluster, i: usize, create: bool) !void {
        var others: [2]node.Peer = undefined;
        for (0..2) |k| others[k] = self.peers[(i + 1 + k) % 3];
        self.nodes[i] = try node.Node.create(std.heap.c_allocator, .{
            .id = i + 1,
            .listen = self.peers[i].address,
            .peers = &others,
            .data_dir = self.dirs[i].path,
            .create = create,
            .peer_key = peer_key,
            .client_key = client_key,
        });
        self.threads[i] = try std.Thread.spawn(.{}, run, .{self.nodes[i]});
    }
    fn run(n: *node.Node) void {
        n.run() catch |err| std.debug.panic("node {d}: {t}", .{ n.config.id, err });
    }
    fn stop(self: *Cluster, i: usize) void {
        const t = self.threads[i] orelse return;
        self.nodes[i].stop();
        t.join();
        self.threads[i] = null;
        self.nodes[i].destroy();
    }
    fn init(self: *Cluster) !void {
        self.* = .{};
        for (&self.peers, 1..) |*p, id| {
            // Free a moment ago.
            const fd, const address = try net.listen(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 });
            _ = std.c.close(fd);
            p.* = .{ .id = id, .address = address };
        }
        for (&self.dirs) |*d| d.* = try .init();
        for (0..3) |i| try self.start(i, true);
    }
    fn deinit(self: *Cluster) void {
        for (0..3) |i| self.stop(i);
        for (self.dirs) |d| d.deinit();
    }
    fn client_(self: *Cluster, key: secure.Key, timeout: u64) !client.Client {
        const a = [_]net.Address{ self.peers[0].address, self.peers[1].address, self.peers[2].address };
        return .init(gpa, &a, .{ .key = key, .timeout_ms = timeout, .attempt_ms = 1000 });
    }
};

test "three nodes, their clients, and one node away" {
    testing.log_level = .err;
    var cluster: Cluster = undefined;
    try cluster.init();
    defer cluster.deinit();
    var c = try cluster.client_(Cluster.client_key, 60_000);
    defer c.deinit();
    const v = try c.set("a", "1", 0);
    const big: [kv.max_value]u8 = @splat('b');
    _ = try c.set("big", &big, 0);
    {
        const x = (try c.get("a")).?;
        defer x.deinit(gpa);
        try testing.expectEqualStrings("1", x.value);
        try testing.expectEqual(v, x.version);
        const y = (try c.get("big")).?;
        defer y.deinit(gpa);
        try testing.expectEqualStrings(&big, y.value);
    }
    try testing.expectEqual(v, (try c.cas("a", 0, "2", 0)).other_version);
    try testing.expect((try c.cas("a", v, "2", 0)).done > v);
    try testing.expectError(error.Invalid, c.get(""));

    for (0..3) |i| {
        cluster.stop(i);
        _ = try c.set("while", "away", 0);
        try cluster.start(i, false);
        const x = (try c.get("a")).?;
        defer x.deinit(gpa);
        try testing.expectEqualStrings("2", x.value);
    }
    const keys = try c.list("", "a", 10);
    defer c.freeList(keys);
    try testing.expectEqual(2, keys.len);
    try testing.expectEqualStrings("big", keys[0]);
    try testing.expect(try c.delete("a"));
    try testing.expect(!try c.delete("a"));
    try testing.expectEqual(null, try c.get("a"));

    // The wrong key, and the peers' key, which is not for clients.
    for ([_]secure.Key{ secure.no_key, Cluster.peer_key }) |key| {
        var x = try cluster.client_(key, 300);
        defer x.deinit();
        try testing.expectError(error.Timeout, x.get("big"));
    }
}

/// Passes on what a client says at `rate` bytes in a millisecond, and the answers at once.
const Slow = struct {
    listener: std.c.fd_t,
    to: net.Address,
    rate: usize,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Slow) void {
        var left: ?std.c.fd_t = null;
        var right: std.c.fd_t = -1;
        var queue: std.ArrayListUnmanaged(u8) = .empty;
        defer queue.deinit(std.heap.c_allocator);
        var buf: [64 * 1024]u8 = undefined;
        defer if (left) |fd| {
            _ = std.c.close(fd);
            _ = std.c.close(right);
        };
        while (!self.stop.load(.acquire)) {
            net.pause(1);
            if (left == null) {
                left = (net.accept(self.listener) catch null) orelse continue;
                right = net.connect(self.to) orelse @panic("no connection");
                queue.clearRetainingCapacity();
                while (!net.wait(right, true, 100)) {}
            }
            self.pass(left.?, right, &queue, &buf) catch {
                _ = std.c.close(left.?);
                _ = std.c.close(right);
                left = null;
            };
        }
    }
    fn pass(self: *Slow, left: std.c.fd_t, right: std.c.fd_t, queue: *std.ArrayListUnmanaged(u8), buf: []u8) !void {
        if (try net.read(left, buf[0..self.rate])) |n| try queue.appendSlice(std.heap.c_allocator, buf[0..n]);
        const n = try net.write(right, queue.items) orelse 0;
        std.mem.copyForwards(u8, queue.items, queue.items[n..]);
        queue.items.len -= n;
        const back = try net.read(right, buf) orelse return;
        var done: usize = 0;
        while (done < back) done += try net.write(left, buf[done..back]) orelse 0;
    }
};

test "a large value gets through a slow way" {
    testing.log_level = .err;
    const s = try Scratch.init();
    defer s.deinit();
    const n = try node.Node.create(std.heap.c_allocator, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{}, .data_dir = s.path, .create = true });
    const t = try std.Thread.spawn(.{}, Cluster.run, .{n});
    defer {
        n.stop();
        t.join();
        n.destroy();
    }
    const listener, const address = try net.listen(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 });
    defer _ = std.c.close(listener);
    // It takes half a second at least, five times as long as the first attempt.
    var slow: Slow = .{ .listener = listener, .to = n.address, .rate = 2000 };
    const between = try std.Thread.spawn(.{}, Slow.run, .{&slow});
    defer {
        slow.stop.store(true, .release);
        between.join();
    }
    var c = try client.Client.init(gpa, &.{address}, .{ .timeout_ms = 20_000, .attempt_ms = 100 });
    defer c.deinit();
    const big: [kv.max_value]u8 = @splat('b');
    _ = try c.set("big", &big, 0);
}

/// Speaks as a node to one client, and answers each request with the next of these; null: it hangs up.
fn oneNode(listener: std.c.fd_t, list: []const ?kv.Status, left: *std.atomic.Value(usize)) void {
    var next: usize = 0;
    while (next < list.len) {
        const fd = (net.accept(listener) catch null) orelse {
            net.pause(1);
            continue;
        };
        defer _ = std.c.close(fd);
        var theirs: [secure.hello_size]u8 = undefined;
        readAll(fd, &theirs) catch continue;
        const secret = secure.Secret.from(net.random(32)) catch unreachable;
        const own = (secure.Hello{ .role = .peer, .id = 1, .public = secret.public }).bytes();
        _ = net.write(fd, &own) catch continue;
        var channel = secure.Channel.init(secure.no_key, secret, &theirs, &own, false) catch unreachable;
        while (next < list.len) {
            // One frame: its length, and what follows.
            var buf: [4096]u8 = undefined;
            readAll(fd, buf[0..4]) catch break;
            const len = std.mem.readInt(u32, buf[0..4], .little);
            readAll(fd, buf[4..][0..len]) catch break;
            const f = (channel.open(buf[0 .. 4 + len], 4096) catch unreachable).?;
            const status = list[next];
            next += 1;
            left.store(list.len - next, .release);
            var w: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
            defer w.deinit();
            w.writer.writeAll(f.message[0..8]) catch unreachable;
            wire.encodeReply(.{ .status = status orelse break, .version = 7 }, &w.writer) catch unreachable;
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(std.heap.c_allocator);
            channel.seal(std.heap.c_allocator, &out, &.{w.written()}) catch unreachable;
            _ = net.write(fd, out.items) catch break;
        }
    }
}

fn readAll(fd: std.c.fd_t, into: []u8) !void {
    var have: usize = 0;
    while (have < into.len) have += try net.read(fd, into[have..]) orelse {
        _ = net.wait(fd, false, 1000);
        continue;
    };
}

test "a client says that a write failed only when it can't have been done" {
    const S = kv.Status;
    const Case = struct { list: []const ?S, want: client.Error!u64 };
    // The first request opens the session.
    for ([_]Case{
        .{ .list = &.{ S.ok, S.full }, .want = error.LogFull },
        .{ .list = &.{ S.ok, S.busy, S.full }, .want = error.LogFull },
        .{ .list = &.{ S.ok, null, S.full, S.ok }, .want = 7 },
        .{ .list = &.{ S.ok, S.unknown, S.full, S.full, S.ok }, .want = 7 },
    }) |case| {
        const listener, const address = try net.listen(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 });
        defer _ = std.c.close(listener);
        var left: std.atomic.Value(usize) = .init(case.list.len);
        const t = try std.Thread.spawn(.{}, oneNode, .{ listener, case.list, &left });
        var c = try client.Client.init(gpa, &.{address}, .{ .timeout_ms = 60_000, .attempt_ms = 60_000 });
        const got = c.set("a", "1", 0);
        const rest = left.load(.acquire);
        c.deinit();
        if (rest == 0) t.join() else t.detach();
        try testing.expectEqual(case.want, got);
        try testing.expectEqual(0, rest);
    }
}

test "without keys only this machine is spoken to" {
    const here: net.Address = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 };
    const all: net.Address = .{ .ip = .{ 0, 0, 0, 0 }, .port = 0 };
    const away = [_]node.Peer{.{ .id = 2, .address = .{ .ip = .{ 10, 0, 0, 1 }, .port = 1 } }};
    const key: secure.Key = @splat(1);
    try testing.expectError(error.KeyNeeded, node.Node.create(gpa, .{ .id = 1, .listen = all, .peers = &.{}, .data_dir = "/nowhere" }));
    try testing.expectError(error.KeyNeeded, node.Node.create(gpa, .{ .id = 1, .listen = all, .peers = &.{}, .data_dir = "/nowhere", .client_key = key }));
    try testing.expectError(error.KeyNeeded, node.Node.create(gpa, .{ .id = 1, .listen = all, .peers = &.{}, .data_dir = "/nowhere", .peer_key = key }));
    try testing.expectError(error.KeyNeeded, node.Node.create(gpa, .{ .id = 1, .listen = here, .peers = &away, .data_dir = "/nowhere", .client_key = key }));
    try testing.expectError(error.SameKey, node.Node.create(gpa, .{ .id = 1, .listen = here, .peers = &.{}, .data_dir = "/nowhere", .client_key = key, .peer_key = key }));
    try testing.expectError(error.NoDataDirectory, node.Node.create(gpa, .{ .id = 1, .listen = here, .peers = &.{}, .data_dir = "/nowhere" }));
    try testing.expectError(error.KeyNeeded, client.Client.init(gpa, &.{away[0].address}, .{}));
}

test "strangers fill the port, and a client is served all the same" {
    testing.log_level = .err;
    const s = try Scratch.init();
    defer s.deinit();
    const n = try node.Node.create(std.heap.c_allocator, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{}, .data_dir = s.path, .create = true, .stranger_ms = 600_000 });
    const t = try std.Thread.spawn(.{}, Cluster.run, .{n});
    defer {
        n.stop();
        t.join();
        n.destroy();
    }
    var idle: [200]std.c.fd_t = undefined;
    for (&idle) |*fd| fd.* = net.connect(n.address) orelse return error.NoConnection;
    defer for (idle) |fd| {
        _ = std.c.close(fd);
    };
    var c = try client.Client.init(gpa, &.{n.address}, .{ .timeout_ms = 60_000 });
    defer c.deinit();
    _ = try c.set("a", "1", 0);
    for (idle) |fd| _ = net.write(fd, "GET / HTTP/1.1\r\nHost: kv\r\n\r\nGET / HTTP/1.1\r\nHost: kv\r\n\r\n") catch {};
    _ = try c.set("a", "2", 0);

    // A hundred requests at once, more than may be open, are all answered.
    const x = &c.conn.?;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    var buf: [64]u8 = undefined;
    const get = try encoded(.{ .op = .{ .get = .{ .key = "a" } } }, &buf);
    for (0..100) |i| try x.channel.seal(gpa, &out, &.{ std.mem.asBytes(&std.mem.nativeToLittle(u64, 1000 + i)), get });
    var sent: usize = 0;
    while (sent < out.items.len) sent += (try net.write(x.fd, out.items[sent..])) orelse 0;
    var in: [20_000]u8 = undefined;
    var have: usize = 0;
    var used: usize = 0;
    var answers: usize = 0;
    while (true) {
        while (try x.channel.open(in[used..have], 1000)) |f| {
            used += f.used;
            answers += 1;
        }
        if (answers == 100) break;
        if (!net.wait(x.fd, false, 60_000)) return error.NoAnswer;
        have += (try net.read(x.fd, in[have..])) orelse 0;
    }
}

/// A test waits for what is to happen, on a busy machine too. This only ends one that would wait for ever.
const Patience = struct {
    end: ?u64 = null,

    fn turn(p: *Patience, n: *node.Node) !void {
        if (p.end == null) p.end = net.monotonicMs() + 60_000;
        if (net.monotonicMs() > p.end.?) return error.NeverHappened;
        try n.turn(1);
    }
};

/// A client by hand, on a node whose `turn` is called here.
const Raw = struct {
    fd: std.c.fd_t,
    /// What the node calls the connection.
    number: u64 = 0,
    channel: ?secure.Channel = null,
    secret: secure.Secret,
    hello: [secure.hello_size]u8,

    fn call(n: *node.Node, role: secure.Role, id: u64) !Raw {
        const fd = net.connect(n.address) orelse return error.NoConnection;
        const secret: secure.Secret = try .from(net.random(32));
        const hello = (secure.Hello{ .role = role, .id = id, .public = secret.public }).bytes();
        var x: Raw = .{ .fd = fd, .secret = secret, .hello = hello };
        var patience: Patience = .{};
        while (!net.wait(fd, true, 0)) try patience.turn(n);
        if (try net.write(fd, &hello) != hello.len) return error.NotSent;
        var theirs: [secure.hello_size]u8 = undefined;
        var have: usize = 0;
        x.number = try x.numberIn(n, &patience);
        while (have < theirs.len) {
            // Refused.
            have += (net.read(fd, theirs[have..]) catch return x) orelse 0;
            try patience.turn(n);
        }
        x.channel = try .init(secure.no_key, secret, &hello, &theirs, true);
        if (role == .peer) try x.say(n, &std.mem.toBytes(std.mem.nativeToLittle(u64, wal.members(n.ids)))) else try x.ask(n, .{ .op = .{ .get = .{ .key = "a" } } });
        // Closed at once is an answer, too.
        while (!proved(n, role, x.number) and n.conns.contains(x.number)) try patience.turn(n);
        return x;
    }
    /// Of this connection, by the address it calls from.
    fn numberIn(x: *const Raw, n: *node.Node, patience: *Patience) !u64 {
        var own: std.c.sockaddr.in = undefined;
        var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getsockname(x.fd, @ptrCast(&own), &len) != 0) return error.NoName;
        while (true) {
            for (n.conns.values()) |conn| {
                var other: std.c.sockaddr.in = undefined;
                len = @sizeOf(std.c.sockaddr.in);
                if (std.c.getpeername(conn.fd, @ptrCast(&other), &len) == 0 and other.port == own.port) return conn.number;
            }
            try patience.turn(n);
        }
    }
    fn proved(n: *node.Node, role: secure.Role, number: u64) bool {
        const x = n.conns.get(number) orelse return false;
        return x.proved and x.role == role;
    }
    fn say(x: *Raw, n: *node.Node, message: []const u8) !void {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(gpa);
        try x.channel.?.seal(gpa, &out, &.{message});
        var sent: usize = 0;
        while (sent < out.items.len) {
            sent += (net.write(x.fd, out.items[sent..]) catch return) orelse 0;
            try n.turn(0);
        }
    }
    fn ask(x: *Raw, n: *node.Node, r: kv.Request) !void {
        var buf: [200]u8 = @splat(0);
        const b = try encoded(r, buf[8..]);
        try x.say(n, buf[0 .. 8 + b.len]);
    }
};

test "clients leave room for the other nodes" {
    testing.log_level = .err;
    // Both ends are in this process.
    net.allowFiles(2048);
    if (net.fileLimit() < 1400) return error.SkipZigTest;
    const s = try Scratch.init();
    defer s.deinit();
    const peer: node.Peer = .{ .id = 2, .address = .{ .ip = .{ 127, 0, 0, 1 }, .port = 1 } };
    const n = try node.Node.create(gpa, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{peer}, .data_dir = s.path, .create = true });
    defer n.destroy();
    var all: std.ArrayListUnmanaged(Raw) = .empty;
    defer all.deinit(gpa);
    defer for (all.items) |x| {
        _ = std.c.close(x.fd);
    };
    for (0..620) |_| {
        try all.append(gpa, try .call(n, .client, 0));
        // The first one goes on working, so another is given up.
        if (all.items[0].channel != null) try all.items[0].ask(n, .{ .op = .{ .get = .{ .key = "a" } } });
    }
    for (all.items) |x| try testing.expect(x.channel != null);
    try testing.expect(n.conns.contains(all.items[0].number));
    try all.append(gpa, try .call(n, .peer, 2));
    try testing.expect(all.items[all.items.len - 1].channel != null);
    var peers: usize = 0;
    for (n.conns.values()) |x| peers += @intFromBool(x.role == .peer and x.to == null and x.proved);
    try testing.expectEqual(1, peers);
}

test "without files left a node waits, and takes callers when there are some" {
    testing.log_level = .err;
    const s = try Scratch.init();
    defer s.deinit();
    const n = try node.Node.create(gpa, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{}, .data_dir = s.path, .create = true });
    defer n.destroy();
    var before: std.c.rlimit = undefined;
    try testing.expectEqual(0, std.c.getrlimit(.NOFILE, &before));
    const fd = net.connect(n.address) orelse return error.NoConnection;
    defer _ = std.c.close(fd);
    // `fd` is the first number that was free.
    var none = before;
    none.cur = @intCast(fd + 1);
    try testing.expectEqual(0, std.c.setrlimit(.NOFILE, &none));
    var patience: Patience = .{};
    const waited = while (n.accept_after == 0) {
        patience.turn(n) catch |err| break err;
    } else {};
    try testing.expectEqual(0, std.c.setrlimit(.NOFILE, &before));
    try waited;
    try testing.expectEqual(0, n.conns.count());
    // Not asked for again before then.
    try testing.expect(n.accept_after > n.now);
    // Who called before is still there on Linux, and dropped on macOS.
    const again = net.connect(n.address) orelse return error.NoConnection;
    defer _ = std.c.close(again);
    while (n.conns.count() == 0) try patience.turn(n);
}

test "nodes with different lists of nodes don't speak to each other" {
    testing.log_level = .err;
    const nowhere: net.Address = .{ .ip = .{ 127, 0, 0, 1 }, .port = 1 };
    // Two of the three in each list are there: with the same list they elect a leader.
    for ([_]struct { other: raft.NodeId, old: usize }{ .{ .other = 3, .old = 0 }, .{ .other = 4, .old = 0 }, .{ .other = 4, .old = 1 }, .{ .other = 4, .old = 2 } }) |case| {
        const s = [_]Scratch{ try .init(), try .init() };
        defer for (s) |x| x.deinit();
        var n: [2]*node.Node = undefined;
        for (&n, 0..) |*x, i| x.* = try node.Node.create(gpa, .{
            .id = i + 1,
            .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
            .peers = &.{ .{ .id = 2 - i, .address = nowhere }, .{ .id = if (i == 0) 3 else case.other, .address = nowhere } },
            .data_dir = s[i].path,
            .create = true,
            .election_ms = 200,
            .heartbeat_ms = 20,
        });
        defer for (n) |x| x.destroy();
        for (n[0..case.old]) |x| try x.replica.raft.step(.{ .from = x.ids[1], .to = x.config.id, .term = 1, .body = .{ .append = .{ .prev_index = 0, .prev_term = 0, .commit = 0, .round = 0, .entries = &.{.{ .term = 1, .kind = .noop, .data = "" }} } } });
        for (n, 0..) |x, i| x.links[0].peer.address = n[1 - i].address;
        var ended: [2]bool = @splat(false);
        var patience: Patience = .{};
        while (n[0].replica.raft.role != .leader and n[1].replica.raft.role != .leader and
            !ended[0] and !ended[1] and n[0].refused_lists + n[1].refused_lists < 20)
        {
            for (n, &ended) |x, *e| if (!e.*) {
                patience.turn(x) catch |err| {
                    if (err != error.OtherList) return err;
                    e.* = true;
                };
            };
        }
        try testing.expectEqual(case.other == 3, n[0].refused_lists + n[1].refused_lists == 0);
        // A new node ends, and one is enough; a node with something in its log goes on without the other.
        try testing.expectEqual(case.other != 3 and case.old < 2, ended[0] or ended[1]);
        for (ended[0..case.old]) |e| try testing.expect(!e);
    }
}

test "with few files there are fewer clients, and room for the other nodes" {
    try testing.expectEqual(node.Places{}, try node.Places.of(1024));
    try testing.expectError(error.TooFewFiles, node.Places.of(100));
    for (124..700) |limit| {
        const p = try node.Places.of(limit);
        try testing.expect(p.clients >= 16 and p.strangers >= 8);
        try testing.expect(p.clients + p.strangers + 4 * raft.max_nodes + 32 <= limit);
    }
}

test "answers that nobody reads have a limit" {
    testing.log_level = .err;
    const s = try Scratch.init();
    defer s.deinit();
    const n = try node.Node.create(gpa, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{}, .data_dir = s.path, .create = true, .max_out = 20 << 20 });
    defer n.destroy();
    while (n.replica.raft.role != .leader) try n.turn(10);
    const value = try gpa.alloc(u8, kv.max_value);
    defer gpa.free(value);
    @memset(value, 'v');
    var big: std.Io.Writer.Allocating = .init(gpa);
    defer big.deinit();
    var all: [10]Raw = undefined;
    for (&all) |*x| x.* = try .call(n, .client, 0);
    defer for (all) |x| {
        _ = std.c.close(x.fd);
    };
    try all[0].ask(n, .{ .op = .open });
    var patience: Patience = .{};
    while (n.replica.store.sessions.count() == 0) try patience.turn(n);
    try big.writer.writeInt(u64, 0, .little);
    try (kv.Request{ .session = n.replica.store.sessions.keys()[0], .number = 1, .op = .{ .set = .{ .key = "a", .value = value } } }).encode(&big.writer);
    try all[0].say(n, big.written());
    while (n.replica.store.find("a") == null) try patience.turn(n);
    // Each asks for 60 MiB, all in one turn.
    for (&all) |*x| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(gpa);
        var buf: [100]u8 = @splat(0);
        const b = try encoded(.{ .op = .{ .get = .{ .key = "a" } } }, buf[8..]);
        for (0..60) |_| try x.channel.?.seal(gpa, &out, &.{buf[0 .. 8 + b.len]});
        try testing.expectEqual(out.items.len, try net.write(x.fd, out.items));
    }
    const asked = n.next_token;
    while (n.next_token < asked + 10 * 60) {
        try patience.turn(n);
        // Over the limit by what one answer made a list grow.
        try testing.expect(n.most_queued <= 40 << 20);
    }
    var y = try Raw.call(n, .client, 0);
    defer _ = std.c.close(y.fd);
    try y.ask(n, .{ .op = .open });
}

test "a peer that takes nothing is called again" {
    testing.log_level = .err;
    const s = try Scratch.init();
    defer s.deinit();
    const deaf, const address = try net.listen(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 });
    defer _ = std.c.close(deaf);
    const n = try node.Node.create(gpa, .{ .id = 1, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .peers = &.{.{ .id = 2, .address = address }}, .data_dir = s.path, .create = true, .stuck_ms = 600_000 });
    defer n.destroy();
    var patience: Patience = .{};
    var heard: std.ArrayListUnmanaged(std.c.fd_t) = .empty;
    defer heard.deinit(gpa);
    defer for (heard.items) |fd| {
        _ = std.c.close(fd);
    };
    const x = while (true) {
        try patience.turn(n);
        if (try net.accept(deaf)) |fd| {
            try heard.append(gpa, fd);
            const secret: secure.Secret = try .from(net.random(32));
            _ = try net.write(fd, &(secure.Hello{ .role = .peer, .id = 2, .public = secret.public }).bytes());
        }
        const x = n.conns.get(n.links[0].conn orelse continue) orelse continue;
        if (x.state == .ready) break x;
    };
    n.config.stuck_ms = 200;
    const old = x.number;
    // More than the system keeps for a connection.
    try x.out.appendNTimes(n.gpa, 0, 16 << 20);
    while (n.links[0].conn == null or n.links[0].conn.? == old) try patience.turn(n);
}
