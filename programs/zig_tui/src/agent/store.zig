//! The storage seam: what the frontend keeps for itself between turns — the operator's
//! prompt history (Up/Down in the composer) and an index of sessions (the picker). The
//! runtime's own session log is the runtime's (`10-session.md`); this is only the host's
//! index of it. `MemoryStore` keeps both in memory for the life of the process.

const std = @import("std");

pub const SessionMeta = struct {
    id: []const u8,
    model: []const u8 = "",
    title: []const u8 = "",
    turns: u32 = 0,
    /// Session-cumulative cost from the last `usage` seen, when one was.
    cost_usd: ?f64 = null,
    /// Host monotonic ms of the last turn, for ordering (most recent first).
    last_used_ms: u64 = 0,
};

pub const Store = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        append_history: *const fn (*anyopaque, text: []const u8) anyerror!void,
        /// Oldest first. Borrowed: valid until the next append.
        history: *const fn (*anyopaque) []const []const u8,
        upsert_session: *const fn (*anyopaque, meta: SessionMeta) anyerror!void,
        /// Most recently used first. Borrowed: valid until the next upsert.
        sessions: *const fn (*anyopaque) []const SessionMeta,
    };

    pub fn appendHistory(self: Store, text: []const u8) !void {
        return self.vtable.append_history(self.ptr, text);
    }
    pub fn history(self: Store) []const []const u8 {
        return self.vtable.history(self.ptr);
    }
    pub fn upsertSession(self: Store, meta: SessionMeta) !void {
        return self.vtable.upsert_session(self.ptr, meta);
    }
    pub fn sessions(self: Store) []const SessionMeta {
        return self.vtable.sessions(self.ptr);
    }
};

pub const MemoryStore = struct {
    arena: std.heap.ArenaAllocator,
    hist: std.ArrayListUnmanaged([]const u8) = .empty,
    index: std.ArrayListUnmanaged(SessionMeta) = .empty,
    /// History entries kept; older ones are dropped.
    max_history: usize = 500,

    pub fn init(allocator: std.mem.Allocator) MemoryStore {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *MemoryStore) void {
        self.arena.deinit();
    }

    pub fn store(self: *MemoryStore) Store {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Store.VTable{
        .append_history = appendHistory,
        .history = history,
        .upsert_session = upsertSession,
        .sessions = sessions,
    };

    fn cast(p: *anyopaque) *MemoryStore {
        return @ptrCast(@alignCast(p));
    }

    fn appendHistory(p: *anyopaque, text: []const u8) anyerror!void {
        const self = cast(p);
        if (text.len == 0) return;
        if (self.hist.items.len > 0 and std.mem.eql(u8, self.hist.items[self.hist.items.len - 1], text)) return;
        const a = self.arena.allocator();
        try self.hist.append(a, try a.dupe(u8, text));
        if (self.hist.items.len > self.max_history) _ = self.hist.orderedRemove(0);
    }

    fn history(p: *anyopaque) []const []const u8 {
        return cast(p).hist.items;
    }

    fn upsertSession(p: *anyopaque, meta: SessionMeta) anyerror!void {
        const self = cast(p);
        const a = self.arena.allocator();
        var i: usize = 0;
        while (i < self.index.items.len) : (i += 1) {
            if (std.mem.eql(u8, self.index.items[i].id, meta.id)) break;
        }
        var m = meta;
        m.id = try a.dupe(u8, meta.id);
        m.model = try a.dupe(u8, meta.model);
        m.title = try a.dupe(u8, meta.title);
        if (i < self.index.items.len) {
            const old = self.index.items[i];
            if (m.model.len == 0) m.model = old.model;
            if (m.title.len == 0) m.title = old.title;
            if (m.cost_usd == null) m.cost_usd = old.cost_usd;
            if (m.turns == 0) m.turns = old.turns;
            _ = self.index.orderedRemove(i);
        }
        try self.index.insert(a, 0, m);
    }

    fn sessions(p: *anyopaque) []const SessionMeta {
        return cast(p).index.items;
    }
};

test "memory store keeps history in order and sessions most recent first" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    const s = ms.store();
    try s.appendHistory("one");
    try s.appendHistory("two");
    try s.appendHistory("two");
    try std.testing.expectEqual(@as(usize, 2), s.history().len);
    try s.upsertSession(.{ .id = "a", .title = "first" });
    try s.upsertSession(.{ .id = "b", .title = "second" });
    try s.upsertSession(.{ .id = "a", .model = "m", .turns = 2 });
    try std.testing.expectEqualStrings("a", s.sessions()[0].id);
    try std.testing.expectEqualStrings("first", s.sessions()[0].title);
    try std.testing.expectEqualStrings("m", s.sessions()[0].model);
}
