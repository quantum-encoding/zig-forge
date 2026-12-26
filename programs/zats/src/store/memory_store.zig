//! In-Memory Message Storage for JetStream

const std = @import("std");
const store = @import("store.zig");
const StoredMessage = store.StoredMessage;
const MessageStore = store.MessageStore;
const StoreError = store.StoreError;

const Content = struct { headers: ?[]u8, data: []u8 };
const Index = @import("index.zig").Index(Content);

pub const MemoryStore = struct {
    index: Index,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) MemoryStore {
        return .{ .index = .{ .allocator = allocator }, .allocator = allocator };
    }

    pub fn deinit(self: *MemoryStore) void {
        var it = self.index.entries.valueIterator();
        while (it.next()) |e| self.free(e.place);
        self.index.deinit();
    }

    fn free(self: *MemoryStore, c: Content) void {
        if (c.headers) |h| self.allocator.free(h);
        self.allocator.free(c.data);
    }

    pub fn messageStore(self: *MemoryStore) MessageStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn from(ptr: *anyopaque) *MemoryStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn storeImpl(ptr: *anyopaque, seq: u64, subject: []const u8, headers: ?[]const u8, data: []const u8, timestamp_ns: i64) StoreError!void {
        const self = from(ptr);
        const h = if (headers) |h| try self.allocator.dupe(u8, h) else null;
        errdefer if (h) |x| self.allocator.free(x);
        const d = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(d);
        const old = self.index.add(seq, .{
            .subject = try self.index.prepare(subject),
            .timestamp_ns = timestamp_ns,
            .raw_size = data.len + if (headers) |x| x.len else 0,
            .place = .{ .headers = h, .data = d },
        });
        if (old) |o| self.free(o.place);
    }

    fn loadImpl(ptr: *anyopaque, seq: u64) ?StoredMessage {
        const e = from(ptr).index.entries.get(seq) orelse return null;
        return .{
            .sequence = seq,
            .subject = e.subject.name,
            .headers = e.place.headers,
            .data = e.place.data,
            .timestamp_ns = e.timestamp_ns,
            .raw_size = @intCast(e.raw_size),
        };
    }

    fn deleteImpl(ptr: *anyopaque, seq: u64) bool {
        const self = from(ptr);
        self.free((self.index.remove(seq) orelse return false).place);
        return true;
    }

    fn purgeImpl(ptr: *anyopaque, filter: ?[]const u8) u64 {
        const self = from(ptr);
        const list = self.index.select(filter) catch return 0;
        defer self.allocator.free(list);
        for (list) |seq| _ = deleteImpl(ptr, seq);
        return list.len;
    }

    fn loadBySubjectImpl(ptr: *anyopaque, subject: []const u8) ?StoredMessage {
        return loadImpl(ptr, from(ptr).index.lastOf(subject) orelse return null);
    }

    fn bytesImpl(ptr: *anyopaque) u64 {
        return from(ptr).index.bytes;
    }

    fn countImpl(ptr: *anyopaque) u64 {
        return from(ptr).index.entries.count();
    }

    fn timeImpl(ptr: *anyopaque, seq: u64) ?i64 {
        return (from(ptr).index.entries.get(seq) orelse return null).timestamp_ns;
    }

    fn subjectImpl(ptr: *anyopaque, seq: u64) ?[]const u8 {
        return (from(ptr).index.entries.get(seq) orelse return null).subject.name;
    }

    fn lastSeqImpl(ptr: *anyopaque) u64 {
        return from(ptr).index.last_seq;
    }

    fn footprintImpl(ptr: *anyopaque) store.Footprint {
        const x = &from(ptr).index;
        // Two allocations for each message, which cost more than they hold.
        return .{ .memory = x.footprint() + x.bytes + 48 * @as(u64, x.entries.count()) };
    }

    fn syncImpl(_: *anyopaque) void {}

    const vtable = MessageStore.VTable{
        .store = &storeImpl,
        .load = &loadImpl,
        .delete = &deleteImpl,
        .purge = &purgeImpl,
        .loadBySubject = &loadBySubjectImpl,
        .bytes = &bytesImpl,
        .count = &countImpl,
        .time = &timeImpl,
        .subject = &subjectImpl,
        .lastSeq = &lastSeqImpl,
        .footprint = &footprintImpl,
        .sync = &syncImpl,
    };
};

// --- Tests ---

test "memory store and load" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo.bar", null, "hello", 1000);
    try std.testing.expectEqual(@as(u64, 1), s.count());
    try std.testing.expectEqual(@as(u64, 5), s.bytes());

    const msg = s.load(1).?;
    try std.testing.expectEqual(@as(u64, 1), msg.sequence);
    try std.testing.expectEqualStrings("foo.bar", msg.subject);
    try std.testing.expectEqualStrings("hello", msg.data);
    try std.testing.expect(msg.headers == null);
}

test "memory store with headers" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo", "NATS/1.0\r\n\r\n", "data", 1000);
    const msg = s.load(1).?;
    try std.testing.expectEqualStrings("NATS/1.0\r\n\r\n", msg.headers.?);
    try std.testing.expectEqual(@as(u64, 16), s.bytes()); // 12 headers + 4 data
}

test "memory store load not found" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try std.testing.expect(s.load(999) == null);
}

test "memory store delete" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo", null, "hello", 1000);
    try std.testing.expectEqual(@as(u64, 1), s.count());

    try std.testing.expect(s.delete(1));
    try std.testing.expectEqual(@as(u64, 0), s.count());
    try std.testing.expectEqual(@as(u64, 0), s.bytes());
    try std.testing.expect(s.load(1) == null);
}

test "memory store delete not found" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try std.testing.expect(!s.delete(999));
}

test "memory store purge all" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo", null, "a", 1000);
    try s.store(2, "bar", null, "b", 2000);
    try s.store(3, "foo", null, "c", 3000);

    const purged = s.purge(null);
    try std.testing.expectEqual(@as(u64, 3), purged);
    try std.testing.expectEqual(@as(u64, 0), s.count());
    try std.testing.expectEqual(@as(u64, 0), s.bytes());
}

test "memory store purge by subject" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo", null, "a", 1000);
    try s.store(2, "bar", null, "b", 2000);
    try s.store(3, "foo", null, "c", 3000);

    const purged = s.purge("foo");
    try std.testing.expectEqual(@as(u64, 2), purged);
    try std.testing.expectEqual(@as(u64, 1), s.count());

    // bar should still exist
    const msg = s.load(2).?;
    try std.testing.expectEqualStrings("bar", msg.subject);
}

test "memory store load by subject (last message)" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    var s = ms.messageStore();

    try s.store(1, "foo", null, "first", 1000);
    try s.store(2, "foo", null, "second", 2000);
    try s.store(3, "bar", null, "other", 3000);

    const msg = s.loadBySubject("foo").?;
    try std.testing.expectEqual(@as(u64, 2), msg.sequence);
    try std.testing.expectEqualStrings("second", msg.data);

    try std.testing.expect(s.loadBySubject("missing") == null);
}

test "memory store when memory ends" {
    var ms = MemoryStore.init(std.testing.allocator);
    defer ms.deinit();
    const s = ms.messageStore();
    for (0..40) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        ms.allocator = failing.allocator();
        ms.index.allocator = failing.allocator();
        const result = s.store(1, "a", "h", "d", 0);
        ms.allocator = std.testing.allocator;
        ms.index.allocator = std.testing.allocator;
        result catch {
            try std.testing.expectEqual(0, s.count());
            continue;
        };
        return try std.testing.expectEqual(2, s.bytes());
    }
    return error.NeverEnough;
}
