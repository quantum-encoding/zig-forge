//! What the committed entries make: keys with values, versions and an end, and the sessions of clients.
//!
//! Every node carries out the same entries and must come to the same result, so nothing here looks at a clock: the
//! time comes with the entries, from the leader that proposed them, and never goes back.
//!
//! A client opens a session and numbers its requests in it. A request that is sent again, because no answer came,
//! is carried out once. Sessions that nobody has used for longest are forgotten when there are too many; what comes
//! in them then is refused, since nobody can say any more whether it was carried out.

const std = @import("std");
const raft = @import("raft.zig");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;

pub const max_key = 4096;
pub const max_value = 1 << 20;
pub const max_sessions = 10_000;

pub const Status = enum(u8) {
    ok = 0,
    not_found = 1,
    /// The key has another version than was expected.
    version = 2,
    /// The session is not known, or no longer. The request was not carried out now.
    session = 3,
    /// A later request of the session was carried out already.
    old = 4,
    /// Ask the node that is named, or another one.
    not_leader = 5,
    /// It is not known whether it was or will be carried out: ask again, with the same number.
    unknown = 6,
    /// The log has reached its limit.
    full = 7,
    invalid = 8,
    /// Too many requests are waiting.
    busy = 9,
};

/// One request, as on the wire and, behind a time, in the log.
pub const Request = struct {
    session: u64 = 0,
    number: u64 = 0,
    op: Op,

    pub const Tag = enum(u8) { open = 1, set = 2, delete = 3, cas = 4, get = 5, list = 6, clock = 7 };
    pub const Op = union(Tag) {
        open,
        set: struct { ttl_ms: u64 = 0, key: []const u8, value: []const u8 },
        delete: struct { key: []const u8 },
        /// Version 0: the key must not be there.
        cas: struct { version: u64, ttl_ms: u64 = 0, key: []const u8, value: []const u8 },
        get: struct { key: []const u8 },
        list: struct { limit: u32, after: []const u8 = "", prefix: []const u8 },
        /// Only the leader itself says this, to let time pass.
        clock,
    };

    pub fn isRead(r: Request) bool {
        return r.op == .get or r.op == .list;
    }

    pub fn encode(r: Request, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte(@intFromEnum(r.op));
        try w.writeInt(u64, r.session, .little);
        try w.writeInt(u64, r.number, .little);
        switch (r.op) {
            .open, .clock => {},
            .set => |o| {
                try w.writeInt(u64, o.ttl_ms, .little);
                try writeKey(w, o.key);
                try w.writeAll(o.value);
            },
            .delete => |o| try writeKey(w, o.key),
            .cas => |o| {
                try w.writeInt(u64, o.version, .little);
                try w.writeInt(u64, o.ttl_ms, .little);
                try writeKey(w, o.key);
                try w.writeAll(o.value);
            },
            .get => |o| try writeKey(w, o.key),
            .list => |o| {
                try w.writeInt(u32, o.limit, .little);
                try writeKey(w, o.after);
                try writeKey(w, o.prefix);
            },
        }
    }

    fn writeKey(w: *std.Io.Writer, key: []const u8) !void {
        try w.writeInt(u16, std.math.cast(u16, key.len) orelse return error.WriteFailed, .little);
        try w.writeAll(key);
    }

    /// The slices point into `bytes`.
    pub fn decode(bytes: []const u8) error{Invalid}!Request {
        var r: Reader = .{ .rest = bytes };
        const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.Invalid;
        var q: Request = .{ .session = try r.int(u64), .number = try r.int(u64), .op = undefined };
        q.op = switch (tag) {
            .open => .open,
            .clock => .clock,
            .set => .{ .set = .{ .ttl_ms = try r.int(u64), .key = try r.key(1), .value = try r.value() } },
            .delete => .{ .delete = .{ .key = try r.key(1) } },
            .cas => .{ .cas = .{ .version = try r.int(u64), .ttl_ms = try r.int(u64), .key = try r.key(1), .value = try r.value() } },
            .get => .{ .get = .{ .key = try r.key(1) } },
            .list => .{ .list = .{ .limit = try r.int(u32), .after = try r.key(0), .prefix = try r.key(0) } },
        };
        if (r.rest.len > 0) return error.Invalid;
        return q;
    }

    const Reader = struct {
        rest: []const u8,

        fn take(r: *Reader, n: usize) error{Invalid}![]const u8 {
            if (n > r.rest.len) return error.Invalid;
            defer r.rest = r.rest[n..];
            return r.rest[0..n];
        }
        fn int(r: *Reader, comptime T: type) error{Invalid}!T {
            return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
        }
        fn key(r: *Reader, least: usize) error{Invalid}![]const u8 {
            const n = try r.int(u16);
            if (n < least or n > max_key) return error.Invalid;
            return r.take(n);
        }
        fn value(r: *Reader) error{Invalid}![]const u8 {
            if (r.rest.len > max_value) return error.Invalid;
            return r.take(r.rest.len);
        }
    };
};

pub const Result = struct {
    status: Status,
    /// The entry that did it, which is also the version it gave the key. Of a failed `cas`, the version there is.
    version: u64 = 0,
};

pub const Item = struct {
    by_key: ByKey.Node,
    by_end: ByEnd.Node,
    value: []u8,
    version: u64,
    /// 0: it stays.
    ends: u64,
};

fn keyOrder(a: []const u8, b: []const u8) Order {
    return std.mem.order(u8, a, b);
}
const End = struct { at: u64, version: u64 };
fn endOrder(a: End, b: End) Order {
    return if (a.at != b.at) std.math.order(a.at, b.at) else std.math.order(a.version, b.version);
}
const ByKey = std.Treap([]const u8, keyOrder);
const ByEnd = std.Treap(End, endOrder);

const Session = struct { number: u64 = 0, result: Result = .{ .status = .ok }, used: u64 };

pub const Store = struct {
    gpa: Allocator,
    keys: ByKey = .{},
    ends: ByEnd = .{},
    count: usize = 0,
    sessions: std.AutoArrayHashMapUnmanaged(u64, Session) = .empty,
    /// Milliseconds since 1970, by the leaders' clocks.
    now: u64 = 0,
    applied: u64 = 0,

    /// `seed` shapes the trees, so that nobody can choose keys that make them deep.
    pub fn init(gpa: Allocator, seed: u64) Store {
        var s: Store = .{ .gpa = gpa };
        s.keys.prng.xorshift = @as(usize, @truncate(seed)) | 1;
        s.ends.prng.xorshift = @as(usize, @truncate(seed *% 0x9e3779b97f4a7c15)) | 1;
        return s;
    }

    pub fn deinit(self: *Store) void {
        while (self.keys.root) |node| self.remove(@fieldParentPtr("by_key", node));
        self.sessions.deinit(self.gpa);
    }

    /// An error means that this node can't go on: the others did carry it out.
    pub fn apply(self: *Store, index: u64, data: []const u8) error{ OutOfMemory, Invalid }!Result {
        if (data.len < 8) return error.Invalid;
        const r = try Request.decode(data[8..]);
        self.applied = index;
        self.now = @max(self.now, std.mem.readInt(u64, data[0..8], .little));
        while (self.ends.getMin()) |node| {
            if (node.key.at > self.now) break;
            self.remove(@fieldParentPtr("by_end", node));
        }
        switch (r.op) {
            .clock => return .{ .status = .ok, .version = index },
            .open => {
                if (self.sessions.count() >= max_sessions) {
                    var oldest: usize = 0;
                    for (self.sessions.values(), 0..) |s, i| {
                        if (s.used < self.sessions.values()[oldest].used) oldest = i;
                    }
                    self.sessions.swapRemoveAt(oldest);
                }
                try self.sessions.put(self.gpa, index, .{ .used = index });
                return .{ .status = .ok, .version = index };
            },
            .get, .list => return error.Invalid,
            .set, .delete, .cas => {},
        }
        const session = self.sessions.getPtr(r.session) orelse return .{ .status = .session };
        session.used = index;
        if (r.number == session.number and r.number != 0) return session.result;
        if (r.number <= session.number) return .{ .status = .old };
        const result: Result = switch (r.op) {
            .set => |o| try self.put(index, o.key, o.value, o.ttl_ms),
            .delete => |o| if (self.find(o.key)) |item| gone: {
                self.remove(item);
                break :gone .{ .status = .ok, .version = index };
            } else .{ .status = .not_found },
            .cas => |o| cas: {
                const have = if (self.find(o.key)) |item| item.version else 0;
                if (have != o.version) break :cas .{ .status = .version, .version = have };
                break :cas try self.put(index, o.key, o.value, o.ttl_ms);
            },
            else => return error.Invalid,
        };
        session.number = r.number;
        session.result = result;
        return result;
    }

    pub fn put(self: *Store, index: u64, key: []const u8, value: []const u8, ttl_ms: u64) error{OutOfMemory}!Result {
        const own_value = try self.gpa.dupe(u8, value);
        errdefer self.gpa.free(own_value);
        var place = self.keys.getEntryFor(key);
        const item: *Item = if (place.node) |node| have: {
            const item: *Item = @fieldParentPtr("by_key", node);
            self.setEnd(item, 0);
            self.gpa.free(item.value);
            break :have item;
        } else new: {
            const own_key = try self.gpa.dupe(u8, key);
            errdefer self.gpa.free(own_key);
            const item = try self.gpa.create(Item);
            item.ends = 0;
            place.key = own_key;
            place.set(&item.by_key);
            self.count += 1;
            break :new item;
        };
        item.value = own_value;
        item.version = index;
        if (ttl_ms > 0) self.setEnd(item, self.now +| ttl_ms);
        return .{ .status = .ok, .version = index };
    }

    fn setEnd(self: *Store, item: *Item, at: u64) void {
        if (item.ends != 0) {
            var place = self.ends.getEntryForExisting(&item.by_end);
            place.set(null);
        }
        item.ends = at;
        if (at == 0) return;
        var place = self.ends.getEntryFor(.{ .at = at, .version = item.version });
        place.set(&item.by_end);
    }

    fn remove(self: *Store, item: *Item) void {
        self.setEnd(item, 0);
        const key = item.by_key.key;
        var place = self.keys.getEntryForExisting(&item.by_key);
        place.set(null);
        self.gpa.free(key);
        self.gpa.free(item.value);
        self.gpa.destroy(item);
        self.count -= 1;
    }

    // ---- reading ----

    /// What came of this request, if it is the last one of its session and was carried out.
    pub fn done(self: *const Store, r: Request) ?Result {
        const session = self.sessions.get(r.session) orelse return null;
        return if (r.number == session.number and r.number != 0) session.result else null;
    }

    /// Something has ended by this time, but time has not come so far here.
    pub fn isLate(self: *const Store, now: u64) bool {
        const node = self.ends.getMin() orelse return false;
        return node.key.at <= now;
    }

    pub fn find(self: *Store, key: []const u8) ?*Item {
        const node = self.keys.getEntryFor(key).node orelse return null;
        return @fieldParentPtr("by_key", node);
    }

    /// The first key behind `after` that begins with `prefix`, in order of their bytes.
    pub fn next(self: *Store, prefix: []const u8, after: []const u8) ?*const Item {
        const skip = keyOrder(after, prefix) != .lt;
        const from = if (skip) after else prefix;
        var best: ?*ByKey.Node = null;
        var node = self.keys.root;
        while (node) |n| {
            const order = keyOrder(n.key, from);
            if (order == .gt or (order == .eq and !skip)) {
                best = n;
                node = n.children[0];
            } else node = n.children[1];
        }
        const found = best orelse return null;
        if (!std.mem.startsWith(u8, found.key, prefix)) return null;
        return @fieldParentPtr("by_key", found);
    }

    /// Of all that must be the same on every node.
    pub fn digest(self: *Store) u64 {
        var h: std.hash.Wyhash = .init(0);
        var it = self.keys.inorderIterator();
        while (it.next()) |node| {
            const item: *Item = @fieldParentPtr("by_key", node);
            h.update(node.key);
            h.update(std.mem.asBytes(&[_]u64{ node.key.len, item.version, item.ends, item.value.len }));
            h.update(item.value);
        }
        h.update(std.mem.asBytes(&[_]u64{ self.now, self.applied, self.sessions.count() }));
        return h.final();
    }
};
