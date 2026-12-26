//! NATS Message Router
//!
//! Wraps the SubjectTrie with subscription lifecycle management,
//! queue group delivery logic, and message routing.

const std = @import("std");
const trie_mod = @import("trie.zig");
const subject_mod = @import("subject.zig");
const hash_mod = @import("hash.zig");
const NameMap = hash_mod.NameMap;

pub const Subscription = struct {
    sid: []const u8, // owned
    subject: []const u8, // owned
    queue_group: ?[]const u8, // owned
    conn_id: u64,
    max_msgs: ?u64,
    delivered: u64,
    /// Bytes it is charged with.
    cost: usize,
    /// The others of its connection.
    next: ?*Subscription,
    prev: ?*Subscription,

    pub fn shouldAutoUnsub(self: *const Subscription) bool {
        return self.delivered >= (self.max_msgs orelse return false);
    }
};

/// `sid` is good until subscriptions change.
pub const DeliveryTarget = struct {
    conn_id: u64,
    sid: []const u8,
};

pub const Limits = struct {
    /// Memory for the subscriptions of one connection, and of all.
    connection: usize = 32 << 20,
    total: usize = 512 << 20,
};

const Key = struct { conn_id: u64, sid: []const u8 };
pub const KeyContext = struct {
    pub fn hash(_: KeyContext, k: Key) u64 {
        return hash_mod.of(k.conn_id, k.sid);
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.conn_id == b.conn_id and std.mem.eql(u8, a.sid, b.sid);
    }
};
const Owner = struct { first: ?*Subscription, cost: usize };

pub const Router = struct {
    trie: trie_mod.SubjectTrie(*Subscription),
    by_sid: std.HashMapUnmanaged(Key, *Subscription, KeyContext, std.hash_map.default_max_load_percentage) = .empty,
    by_conn: std.AutoHashMapUnmanaged(u64, Owner) = .empty,
    limits: Limits = .{},
    cost: usize = 0,
    /// Whose turn it is in a queue group.
    turn: u64 = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !Router {
        return .{ .trie = try .init(allocator), .allocator = allocator };
    }

    pub fn deinit(self: *Router) void {
        var it = self.by_sid.valueIterator();
        while (it.next()) |sub| self.destroy(sub.*);
        self.by_sid.deinit(self.allocator);
        self.by_conn.deinit(self.allocator);
        self.trie.deinit();
    }

    fn destroy(self: *Router, sub: *Subscription) void {
        self.allocator.free(sub.sid);
        self.allocator.free(sub.subject);
        if (sub.queue_group) |qg| self.allocator.free(qg);
        self.allocator.destroy(sub);
    }

    /// An estimate from above of what it takes here and in the trie.
    fn costOf(sid: []const u8, subject: []const u8, queue_group: ?[]const u8) usize {
        var tokens: usize = 1;
        for (subject) |c| tokens += @intFromBool(c == '.');
        return 512 + sid.len + 2 * subject.len + (if (queue_group) |q| q.len else 0) + tokens * 384;
    }

    /// A sid that the connection already uses keeps what it has.
    pub fn subscribe(self: *Router, conn_id: u64, sid: []const u8, subject: []const u8, queue_group: ?[]const u8) !*Subscription {
        if (!subject_mod.validPattern(subject)) return error.InvalidSubject;
        if (self.by_sid.get(.{ .conn_id = conn_id, .sid = sid })) |sub| return sub;
        const cost = costOf(sid, subject, queue_group);
        const had: Owner = self.by_conn.get(conn_id) orelse .{ .first = null, .cost = 0 };
        if (had.cost + cost > self.limits.connection or self.cost + cost > self.limits.total) return error.TooManySubscriptions;

        const a = self.allocator;
        const sub = try a.create(Subscription);
        errdefer a.destroy(sub);
        const owned_sid = try a.dupe(u8, sid);
        errdefer a.free(owned_sid);
        const owned_subject = try a.dupe(u8, subject);
        errdefer a.free(owned_subject);
        const owned_group = if (queue_group) |q| try a.dupe(u8, q) else null;
        errdefer if (owned_group) |q| a.free(q);
        sub.* = .{
            .sid = owned_sid,
            .subject = owned_subject,
            .queue_group = owned_group,
            .conn_id = conn_id,
            .max_msgs = null,
            .delivered = 0,
            .cost = cost,
            .next = had.first,
            .prev = null,
        };
        try self.by_sid.ensureUnusedCapacity(a, 1);
        try self.by_conn.ensureUnusedCapacity(a, 1);
        try self.trie.insert(subject, sub);
        self.by_sid.putAssumeCapacity(.{ .conn_id = conn_id, .sid = owned_sid }, sub);
        self.by_conn.putAssumeCapacity(conn_id, .{ .first = sub, .cost = had.cost + cost });
        if (had.first) |first| first.prev = sub;
        self.cost += cost;
        return sub;
    }

    fn remove(self: *Router, sub: *Subscription) void {
        std.debug.assert(self.trie.remove(sub.subject, sub, &subEql));
        std.debug.assert(self.by_sid.remove(.{ .conn_id = sub.conn_id, .sid = sub.sid }));
        const owner = self.by_conn.getPtr(sub.conn_id).?;
        owner.cost -= sub.cost;
        self.cost -= sub.cost;
        if (sub.prev) |p| p.next = sub.next else owner.first = sub.next;
        if (sub.next) |n| n.prev = sub.prev;
        if (owner.first == null) _ = self.by_conn.remove(sub.conn_id);
        self.destroy(sub);
    }

    /// Unsubscribe by connection ID and SID.
    pub fn unsubscribe(self: *Router, conn_id: u64, sid: []const u8) bool {
        self.remove(self.by_sid.get(.{ .conn_id = conn_id, .sid = sid }) orelse return false);
        return true;
    }

    /// Ends the subscription after `max_msgs` in all, those already delivered included.
    pub fn setMaxMsgs(self: *Router, conn_id: u64, sid: []const u8, max_msgs: u64) bool {
        const sub = self.by_sid.get(.{ .conn_id = conn_id, .sid = sid }) orelse return false;
        sub.max_msgs = max_msgs;
        if (sub.shouldAutoUnsub()) self.remove(sub);
        return true;
    }

    /// Remove all subscriptions for a connection.
    pub fn removeConnection(self: *Router, conn_id: u64) void {
        while (self.by_conn.get(conn_id)) |owner| self.remove(owner.first.?);
    }

    /// Whether anybody would get a message with this subject.
    pub fn hasInterest(self: *Router, subject: []const u8) bool {
        var matches: std.ArrayListUnmanaged(*Subscription) = .empty;
        defer matches.deinit(self.allocator);
        self.trie.match(subject, &matches) catch return true;
        return matches.items.len > 0;
    }

    /// Who gets a message: every plain subscription that matches, and one of each queue group,
    /// whatever patterns its members have. `skip` gets nothing of its own.
    /// Call `settle` when the targets are no longer needed.
    pub fn routeFrom(self: *Router, subject: []const u8, skip: ?u64) !std.ArrayListUnmanaged(DeliveryTarget) {
        const a = self.allocator;
        var targets: std.ArrayListUnmanaged(DeliveryTarget) = .empty;
        errdefer targets.deinit(a);
        if (std.mem.indexOf(u8, subject, "..") != null or std.mem.endsWith(u8, subject, ".") or std.mem.startsWith(u8, subject, ".")) return targets;

        var matches: std.ArrayListUnmanaged(*Subscription) = .empty;
        defer matches.deinit(a);
        try self.trie.match(subject, &matches);

        // First the members are counted, then the one whose turn it is is found.
        const Group = struct { members: u64 = 0, seen: u64 = 0 };
        var groups: NameMap(Group) = .empty;
        defer groups.deinit(a);
        for (matches.items) |sub| {
            if (sub.conn_id == skip) continue;
            const g = try groups.getOrPutValue(a, sub.queue_group orelse continue, .{});
            g.value_ptr.members += 1;
        }
        try targets.ensureTotalCapacity(a, matches.items.len);
        for (matches.items) |sub| {
            if (sub.conn_id == skip) continue;
            if (sub.queue_group) |qg| {
                const g = groups.getPtr(qg).?;
                defer g.seen += 1;
                if (g.seen != self.turn % g.members) continue;
            }
            sub.delivered += 1;
            try targets.append(a, .{ .conn_id = sub.conn_id, .sid = sub.sid });
        }
        self.turn +%= 1;
        return targets;
    }

    pub fn route(self: *Router, subject: []const u8, _: []const u8) !std.ArrayListUnmanaged(DeliveryTarget) {
        return self.routeFrom(subject, null);
    }

    /// Subscriptions that have had all they asked for end.
    pub fn settle(self: *Router, targets: *std.ArrayListUnmanaged(DeliveryTarget)) void {
        for (targets.items) |t| {
            const sub = self.by_sid.get(.{ .conn_id = t.conn_id, .sid = t.sid }) orelse continue;
            if (sub.shouldAutoUnsub()) self.remove(sub);
        }
        targets.deinit(self.allocator);
    }

    /// Get total subscription count.
    pub fn subscriptionCount(self: *const Router) usize {
        return self.by_sid.count();
    }

    fn subEql(a: *Subscription, b: *Subscription) bool {
        return a == b;
    }
};

// --- Tests ---

test "router subscribe and route" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "foo.bar", null);
    _ = try router.subscribe(2, "1", "foo.baz", null);

    var targets = try router.route("foo.bar", "hello");
    defer router.settle(&targets);

    try std.testing.expectEqual(@as(usize, 1), targets.items.len);
    try std.testing.expectEqual(@as(u64, 1), targets.items[0].conn_id);
}

test "router wildcard routing" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "events.>", null);
    _ = try router.subscribe(2, "1", "events.*", null);

    // "events.login" matches both > and *
    var targets = try router.route("events.login", "data");
    defer router.settle(&targets);
    try std.testing.expectEqual(@as(usize, 2), targets.items.len);

    // "events.login.failed" matches > but not *
    var targets2 = try router.route("events.login.failed", "data");
    defer router.settle(&targets2);
    try std.testing.expectEqual(@as(usize, 1), targets2.items.len);
    try std.testing.expectEqual(@as(u64, 1), targets2.items[0].conn_id);
}

test "router unsubscribe" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "foo.bar", null);
    _ = try router.subscribe(1, "2", "foo.baz", null);

    try std.testing.expectEqual(@as(usize, 2), router.subscriptionCount());

    const removed = router.unsubscribe(1, "1");
    try std.testing.expect(removed);
    try std.testing.expectEqual(@as(usize, 1), router.subscriptionCount());

    var targets = try router.route("foo.bar", "data");
    defer router.settle(&targets);
    try std.testing.expectEqual(@as(usize, 0), targets.items.len);
}

test "router remove connection" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "foo", null);
    _ = try router.subscribe(1, "2", "bar", null);
    _ = try router.subscribe(2, "1", "foo", null);

    try std.testing.expectEqual(@as(usize, 3), router.subscriptionCount());

    router.removeConnection(1);
    try std.testing.expectEqual(@as(usize, 1), router.subscriptionCount());
}

test "router queue group round robin" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "work.tasks", "workers");
    _ = try router.subscribe(2, "1", "work.tasks", "workers");
    _ = try router.subscribe(3, "1", "work.tasks", "workers");

    // Each message should go to exactly one worker
    var conn_hits = [_]u32{ 0, 0, 0 };

    var i: usize = 0;
    while (i < 9) : (i += 1) {
        var targets = try router.route("work.tasks", "job");
        defer router.settle(&targets);
        try std.testing.expectEqual(@as(usize, 1), targets.items.len);
        conn_hits[@intCast(targets.items[0].conn_id - 1)] += 1;
    }

    // Each worker should get 3 messages (round robin)
    try std.testing.expectEqual(@as(u32, 3), conn_hits[0]);
    try std.testing.expectEqual(@as(u32, 3), conn_hits[1]);
    try std.testing.expectEqual(@as(u32, 3), conn_hits[2]);
}

test "router queue group with non-queue subs" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    // Two queue members + one regular subscriber
    _ = try router.subscribe(1, "1", "events", "group1");
    _ = try router.subscribe(2, "1", "events", "group1");
    _ = try router.subscribe(3, "1", "events", null); // non-queue

    var targets = try router.route("events", "data");
    defer router.settle(&targets);

    // Should deliver to exactly 2: one queue member + the non-queue subscriber
    try std.testing.expectEqual(@as(usize, 2), targets.items.len);
}

test "router max_msgs auto unsub" {
    const allocator = std.testing.allocator;
    var router = try Router.init(allocator);
    defer router.deinit();

    _ = try router.subscribe(1, "1", "foo", null);
    _ = router.setMaxMsgs(1, "1", 2);

    // First message — delivered
    var t1 = try router.route("foo", "msg1");
    try std.testing.expectEqual(@as(usize, 1), t1.items.len);
    router.settle(&t1);

    // Second message — delivered
    var t2 = try router.route("foo", "msg2");
    try std.testing.expectEqual(@as(usize, 1), t2.items.len);
    router.settle(&t2);

    // Third message — auto-unsubbed (delivered count >= max)
    var t3 = try router.route("foo", "msg3");
    try std.testing.expectEqual(@as(usize, 0), t3.items.len);
    router.settle(&t3);
}

test "a queue group is one, whatever its patterns, and a colon joins nothing" {
    // As nats-server 2.15.4 delivers it.
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();
    _ = try router.subscribe(1, "3", "w.*", "g");
    _ = try router.subscribe(1, "4", "w.x", "g");
    _ = try router.subscribe(1, "5", "a:b", "c");
    _ = try router.subscribe(1, "6", "a", "b:c");
    var one = try router.route("w.x", "");
    defer router.settle(&one);
    try std.testing.expectEqual(1, one.items.len);
}

test "a sid in use keeps its subscription" {
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();
    _ = try router.subscribe(1, "1", "x", null);
    _ = try router.subscribe(1, "1", "x", null);
    _ = try router.subscribe(2, "1", "x", null);
    try std.testing.expectEqual(2, router.subscriptionCount());
}

test "subscriptions are paid for, and what is paid comes back" {
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();
    router.limits = .{ .connection = 100_000, .total = 250_000 };
    var sid: [8]u8 = undefined;
    for (1..4) |conn| {
        const n = for (0..1000) |i| {
            _ = router.subscribe(conn, try std.fmt.bufPrint(&sid, "{d}", .{i}), "a.b.c", null) catch |e| {
                try std.testing.expectEqual(error.TooManySubscriptions, e);
                break i;
            };
        } else return error.NoLimit;
        try std.testing.expect(if (conn < 3) n > 40 else n < 40);
    }
    // Its tokens are what a long subject costs.
    router.removeConnection(1);
    try std.testing.expectError(error.TooManySubscriptions, router.subscribe(1, "1", "a." ++ comptime dots(300) ++ "a", null));
    router.removeConnection(2);
    router.removeConnection(3);
    try std.testing.expectEqual(0, router.cost);
    try std.testing.expectEqual(0, router.by_conn.count());
}

fn dots(comptime n: usize) *const [2 * n]u8 {
    var s: [2 * n]u8 = @splat('a');
    for (0..n) |i| s[2 * i + 1] = '.';
    const done = s;
    return &done;
}

test "an ended subscription takes no memory" {
    var router = try Router.init(std.testing.allocator);
    defer router.deinit();
    _ = try router.subscribe(1, "1", "foo", null);
    var t = try router.route("foo", "");
    router.settle(&t);
    _ = router.setMaxMsgs(1, "1", 2);
    try std.testing.expectEqual(1, router.subscriptionCount());
    t = try router.route("foo", "");
    router.settle(&t);
    try std.testing.expectEqual(0, router.subscriptionCount());
    _ = try router.subscribe(1, "1", "foo", null);
    t = try router.route("foo", "");
    router.settle(&t);
    _ = router.setMaxMsgs(1, "1", 1);
    try std.testing.expectEqual(0, router.subscriptionCount());
}
