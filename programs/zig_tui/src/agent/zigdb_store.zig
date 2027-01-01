//! The storage seam over zig_db (`programs/zig_db`): prompt history and the session index
//! kept in a database file, so they survive between runs. Built with
//! `-Dzig-db=<path to programs/zig_db>`; without it zigix_agent uses `MemoryStore`.
//!
//! Keys (user namespace): `h` + 8-byte big-endian sequence -> the prompt text;
//! `s` + session id -> the session's index entry as compact JSON with a recency sequence.
//! One write transaction per change, committed before the call returns. Reads are served
//! from a `MemoryStore` loaded at open, so the seam's borrowed slices stay valid.

const std = @import("std");
const zig_db = @import("zig_db");
const store_mod = @import("store.zig");

const Store = store_mod.Store;
const SessionMeta = store_mod.SessionMeta;

pub const ZigDbStore = struct {
    allocator: std.mem.Allocator,
    db: *zig_db.Db,
    mem: store_mod.MemoryStore,
    next_hist: u64 = 0,
    next_seq: u64 = 0,

    /// Open (or create) the database file at `path`.
    pub fn openPath(allocator: std.mem.Allocator, path: []const u8) !*ZigDbStore {
        const db = try zig_db.Db.openPath(allocator, path, .{});
        errdefer db.close();
        return init(allocator, db);
    }

    /// Open over any zig_db storage (tests use `MemStorage`).
    pub fn openStorage(allocator: std.mem.Allocator, storage: zig_db.Storage) !*ZigDbStore {
        const db = try zig_db.Db.open(allocator, storage, .{});
        errdefer db.close();
        return init(allocator, db);
    }

    fn init(allocator: std.mem.Allocator, db: *zig_db.Db) !*ZigDbStore {
        const self = try allocator.create(ZigDbStore);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .db = db, .mem = store_mod.MemoryStore.init(allocator) };
        errdefer self.mem.deinit();
        try self.load();
        return self;
    }

    pub fn close(self: *ZigDbStore) void {
        self.db.close();
        self.mem.deinit();
        self.allocator.destroy(self);
    }

    pub fn store(self: *ZigDbStore) Store {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Store.VTable{
        .append_history = appendHistory,
        .history = history,
        .upsert_session = upsertSession,
        .sessions = sessions,
    };

    fn cast(p: *anyopaque) *ZigDbStore {
        return @ptrCast(@alignCast(p));
    }

    const Persisted = struct {
        seq: u64,
        id: []const u8,
        model: []const u8,
        title: []const u8,
        turns: u32,
        cost_usd: ?f64,
    };

    fn load(self: *ZigDbStore) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var txn = try self.db.beginRead();
        defer txn.end();
        var cur = txn.cursor();
        defer cur.deinit();

        var entry = try cur.seek("h");
        while (entry) |e| : (entry = try cur.next()) {
            if (e.key.len != 9 or e.key[0] != 'h') break;
            try self.mem.store().appendHistory(e.value);
            self.next_hist = std.mem.readInt(u64, e.key[1..9], .big) + 1;
        }

        var found: std.ArrayListUnmanaged(Persisted) = .empty;
        entry = try cur.seek("s");
        while (entry) |e| : (entry = try cur.next()) {
            if (e.key.len == 0 or e.key[0] != 's') break;
            const p = std.json.parseFromSliceLeaky(Persisted, a, e.value, .{ .allocate = .alloc_always }) catch continue;
            try found.append(a, p);
            self.next_seq = @max(self.next_seq, p.seq + 1);
        }
        std.mem.sort(Persisted, found.items, {}, struct {
            fn lt(_: void, x: Persisted, y: Persisted) bool {
                return x.seq < y.seq;
            }
        }.lt);
        const mem = self.mem.store();
        for (found.items) |p| try mem.upsertSession(.{ .id = p.id, .model = p.model, .title = p.title, .turns = p.turns, .cost_usd = p.cost_usd });
    }

    fn appendHistory(p: *anyopaque, text: []const u8) anyerror!void {
        const self = cast(p);
        const mem = self.mem.store();
        const h = mem.history();
        if (text.len == 0 or (h.len > 0 and std.mem.eql(u8, h[h.len - 1], text))) return; // a repeat is not kept
        try mem.appendHistory(text);
        var key: [9]u8 = undefined;
        key[0] = 'h';
        std.mem.writeInt(u64, key[1..9], self.next_hist, .big);
        var txn = try self.db.beginWrite();
        errdefer txn.abort();
        try txn.put(&key, text);
        try txn.commit();
        self.next_hist += 1;
    }

    fn history(p: *anyopaque) []const []const u8 {
        return cast(p).mem.store().history();
    }

    fn upsertSession(p: *anyopaque, meta: SessionMeta) anyerror!void {
        const self = cast(p);
        const mem = self.mem.store();
        try mem.upsertSession(meta);
        const merged = mem.sessions()[0];
        const value = try std.json.Stringify.valueAlloc(self.allocator, Persisted{
            .seq = self.next_seq,
            .id = merged.id,
            .model = merged.model,
            .title = merged.title,
            .turns = merged.turns,
            .cost_usd = merged.cost_usd,
        }, .{});
        defer self.allocator.free(value);
        const key = try std.mem.concat(self.allocator, u8, &.{ "s", merged.id });
        defer self.allocator.free(key);
        var txn = try self.db.beginWrite();
        errdefer txn.abort();
        try txn.put(key, value);
        try txn.commit();
        self.next_seq += 1;
    }

    fn sessions(p: *anyopaque) []const SessionMeta {
        return cast(p).mem.store().sessions();
    }
};

test "zig_db store: history and the session index survive a reopen" {
    var storage = zig_db.MemStorage.init(std.testing.allocator);
    defer storage.deinit();
    {
        const s = try ZigDbStore.openStorage(std.testing.allocator, storage.storage());
        defer s.close();
        const st = s.store();
        try st.appendHistory("first prompt");
        try st.appendHistory("second prompt");
        try st.upsertSession(.{ .id = "00000000-0000-4000-8000-000000000001", .model = "conf-model", .title = "first prompt" });
        try st.upsertSession(.{ .id = "00000000-0000-4000-8000-000000000002", .model = "deepseek-chat", .title = "other" });
        try st.upsertSession(.{ .id = "00000000-0000-4000-8000-000000000001", .cost_usd = 0.0005574 });
    }
    const s = try ZigDbStore.openStorage(std.testing.allocator, storage.storage());
    defer s.close();
    const st = s.store();
    try std.testing.expectEqual(@as(usize, 2), st.history().len);
    try std.testing.expectEqualStrings("second prompt", st.history()[1]);
    const list = st.sessions();
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("00000000-0000-4000-8000-000000000001", list[0].id);
    try std.testing.expectEqualStrings("first prompt", list[0].title);
    try std.testing.expectEqual(@as(?f64, 0.0005574), list[0].cost_usd);
    try st.appendHistory("third prompt");
    try std.testing.expectEqual(@as(usize, 3), st.history().len);
}
