//! JetStream Stream Engine
//!
//! A stream captures messages from subjects and stores them durably.
//! Supports retention limits, deduplication, and message access by sequence or subject.

const std = @import("std");
const store_mod = @import("store/store.zig");
const memory_store_mod = @import("store/memory_store.zig");
const file_store_mod = @import("store/file_store.zig");
const headers_mod = @import("headers.zig");
const idOf = @import("hash.zig").id;

/// Only `limits` is done; a stream with another is refused.
pub const RetentionPolicy = enum {
    limits, // Default — discard old when limits exceeded
    interest, // Discard when no consumers have interest
    work_queue, // Discard after acknowledgement
};

pub const DiscardPolicy = enum {
    old, // Discard oldest messages
    new, // Reject new messages
};

pub const StorageType = enum {
    memory,
    file,
};

pub const StreamConfig = struct {
    name: []const u8 = "",
    subjects: []const []const u8 = &.{},
    retention: RetentionPolicy = .limits,
    max_msgs: i64 = -1, // -1 = unlimited
    max_bytes: i64 = -1,
    max_age_ns: i64 = 0, // 0 = unlimited, nanoseconds
    max_msg_size: i32 = -1, // -1 = unlimited
    storage: StorageType = .memory,
    no_ack: bool = false,
    discard: DiscardPolicy = .old,
    duplicate_window_ns: i64 = 120_000_000_000, // 2 minutes in nanoseconds
};

pub const StreamState = struct {
    messages: u64,
    bytes: u64,
    first_seq: u64,
    last_seq: u64,
    first_ts: i64,
    last_ts: i64,
    consumer_count: u64,
};

pub const StreamInfo = struct {
    config: StreamConfig,
    state: StreamState,
    created_ns: i64,
};

pub const PubAck = struct {
    stream: []const u8,
    seq: u64,
    duplicate: bool,
};

/// Ids of messages that came lately, by their hash: how long an id is does not matter then.
const Dedup = struct {
    const Id = [16]u8;
    const Entry = struct { seq: u64, timestamp_ns: i64 };
    /// The oldest is forgotten when there are more.
    const max_entries = 1 << 20;

    map: std.AutoHashMapUnmanaged(Id, Entry) = .empty,
    /// Oldest first from `start` on.
    order: std.ArrayListUnmanaged(Id) = .empty,
    start: usize = 0,

    pub fn count(self: *const Dedup) u32 {
        return self.map.count();
    }

    fn deinit(self: *Dedup, a: std.mem.Allocator) void {
        self.map.deinit(a);
        self.order.deinit(a);
    }

    fn prepare(self: *Dedup, a: std.mem.Allocator) !void {
        if (self.start > self.order.items.len / 2) {
            const rest = self.order.items[self.start..];
            std.mem.copyForwards(Id, self.order.items, rest);
            self.order.shrinkRetainingCapacity(rest.len);
            self.start = 0;
        }
        try self.map.ensureUnusedCapacity(a, 1);
        try self.order.ensureUnusedCapacity(a, 1);
    }

    /// After `prepare`. The id is not there.
    fn add(self: *Dedup, id: Id, entry: Entry) void {
        self.map.putAssumeCapacity(id, entry);
        self.order.appendAssumeCapacity(id); // zig-lens-ignore: ASSUME-CAPACITY `prepare` made the room
        if (self.count() > max_entries) self.dropOldest();
    }

    fn dropOldest(self: *Dedup) void {
        _ = self.map.remove(self.order.items[self.start]);
        self.start += 1;
    }

    fn expire(self: *Dedup, before: i64) void {
        while (self.start < self.order.items.len) {
            if (self.map.get(self.order.items[self.start]).?.timestamp_ns >= before) return;
            self.dropOldest();
        }
    }
};

pub const Stream = struct {
    /// Everything in it is the stream's own.
    config: StreamConfig,
    config_arena: std.heap.ArenaAllocator,
    store: store_mod.MessageStore,
    mem_store: ?*memory_store_mod.MemoryStore,
    file_store_ptr: ?*file_store_mod.FileStore,
    next_seq: u64,
    first_seq: u64,
    first_ts: i64,
    last_ts: i64,
    created_ns: i64,
    dedup_map: Dedup,
    consumer_count: u32,
    /// Those of them that are pushed to.
    push_count: u32 = 0,
    /// What it takes, as the coordinator last counted.
    counted: store_mod.Footprint = .{},
    clock: *const fn () i64,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: StreamConfig) !*Stream {
        return initWithStoreDir(allocator, config, null);
    }

    /// Messages that the store directory has of a stream with this name are taken up.
    pub fn initWithStoreDir(allocator: std.mem.Allocator, config: StreamConfig, store_dir: ?[]const u8) !*Stream {
        if (config.retention != .limits) return error.UnsupportedRetention;
        const s = try allocator.create(Stream);
        errdefer allocator.destroy(s);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var own = config;
        own.name = try arena.allocator().dupe(u8, config.name);
        const subjects = try arena.allocator().alloc([]const u8, config.subjects.len);
        for (subjects, config.subjects) |*to, from| to.* = try arena.allocator().dupe(u8, from);
        own.subjects = subjects;

        s.* = .{
            .config = own,
            .config_arena = arena,
            .mem_store = null,
            .file_store_ptr = null,
            .store = undefined,
            .next_seq = 1,
            .first_seq = 0,
            .first_ts = 0,
            .last_ts = 0,
            .created_ns = getNowNs(),
            .dedup_map = .{},
            .consumer_count = 0,
            .clock = getNowNs,
            .allocator = allocator,
        };
        if (config.storage == .file and store_dir != null) {
            ensureDir(store_dir.?);
            const stream_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ store_dir.?, own.name });
            defer allocator.free(stream_dir);
            const fs = try file_store_mod.FileStore.init(allocator, stream_dir);
            s.file_store_ptr = fs;
            s.store = fs.messageStore();
            errdefer {
                s.dedup_map.deinit(allocator);
                fs.deinit();
            }
            try s.takeUp();
            return s;
        }
        const ms = try allocator.create(memory_store_mod.MemoryStore);
        ms.* = memory_store_mod.MemoryStore.init(allocator);
        s.mem_store = ms;
        s.store = ms.messageStore();
        return s;
    }

    pub fn deinit(self: *Stream) void {
        self.dedup_map.deinit(self.allocator);
        if (self.file_store_ptr) |fs| fs.deinit();
        if (self.mem_store) |ms| {
            ms.deinit();
            self.allocator.destroy(ms);
        }
        self.config_arena.deinit();
        self.allocator.destroy(self);
    }

    /// The end of a deleted stream: its files go too.
    pub fn destroy(self: *Stream) void {
        if (self.file_store_ptr) |fs| fs.destroyFiles();
        self.deinit();
    }

    /// Sequences, times and the ids of late messages from what the store has.
    fn takeUp(self: *Stream) !void {
        const fs = self.file_store_ptr.?;
        self.next_seq = self.store.lastSeq() +| 1;
        const seqs = try fs.index.select(null);
        defer self.allocator.free(seqs);
        if (seqs.len == 0) return;
        self.first_seq = seqs[0];
        self.first_ts = self.store.time(seqs[0]).?;
        for (seqs) |seq| self.last_ts = @max(self.last_ts, self.store.time(seq).?);
        if (self.config.duplicate_window_ns <= 0) return;
        const oldest = self.clock() -| self.config.duplicate_window_ns;
        var from = seqs.len;
        while (from > 0 and seqs.len - from < Dedup.max_entries and self.store.time(seqs[from - 1]).? >= oldest) from -= 1;
        for (seqs[from..]) |seq| {
            const msg = self.store.load(seq) orelse continue;
            defer msg.release(self.allocator);
            const parsed: headers_mod.Headers = .{ .raw = msg.headers orelse continue };
            const id = idOf(parsed.get("Nats-Msg-Id") orelse continue);
            if (self.dedup_map.map.contains(id)) continue;
            try self.dedup_map.prepare(self.allocator);
            self.dedup_map.add(id, .{ .seq = seq, .timestamp_ns = msg.timestamp_ns });
        }
    }

    /// Store a message in the stream. Returns a PubAck.
    pub fn storeMessage(self: *Stream, subject: []const u8, hdrs: ?[]const u8, data: []const u8, msg_id: ?[]const u8) !PubAck {
        // The order of times is that of sequences, whatever the clock does.
        const now_ns = @max(self.clock(), self.last_ts);
        const size: u64 = data.len + if (hdrs) |h| h.len else 0;

        if (self.config.max_msg_size > 0 and size > self.config.max_msg_size) return error.MaxPayloadExceeded;

        self.expireDedup(now_ns);
        const id = if (msg_id != null and self.config.duplicate_window_ns > 0) idOf(msg_id.?) else null;
        if (id) |x| {
            if (self.dedup_map.map.get(x)) |entry| return .{ .stream = self.config.name, .seq = entry.seq, .duplicate = true };
            try self.dedup_map.prepare(self.allocator);
        }

        if (self.config.max_bytes > 0) {
            const had = if (self.config.discard == .new) self.store.bytes() else 0;
            if (had +| size > self.config.max_bytes) return error.MaxBytesExceeded;
        }
        if (self.config.discard == .new and self.config.max_msgs > 0 and self.store.count() >= self.config.max_msgs)
            return error.MaxMsgsExceeded;
        if (self.next_seq == std.math.maxInt(u64)) return error.NoMoreSequences;

        const seq = self.next_seq;
        try self.store.store(seq, subject, hdrs, data, now_ns);
        self.next_seq += 1;
        if (self.store.count() == 1) {
            self.first_seq = seq;
            self.first_ts = now_ns;
        }
        self.last_ts = now_ns;
        if (id) |x| self.dedup_map.add(x, .{ .seq = seq, .timestamp_ns = now_ns });

        self.enforceRetention();
        return .{ .stream = self.config.name, .seq = seq, .duplicate = false };
    }

    /// Get a message by sequence number. The caller releases it.
    pub fn getMessage(self: *Stream, seq: u64) ?store_mod.StoredMessage {
        return self.store.load(seq);
    }

    /// Get the last message for a subject. The caller releases it.
    pub fn getMessageBySubject(self: *Stream, subject: []const u8) ?store_mod.StoredMessage {
        return self.store.loadBySubject(subject);
    }

    /// Delete a specific message by sequence.
    pub fn deleteMessage(self: *Stream, seq: u64) bool {
        if (!self.store.delete(seq)) return false;
        if (seq == self.first_seq) self.advanceFirstSeq();
        return true;
    }

    /// Purge messages, optionally those whose subject matches a pattern.
    pub fn purge(self: *Stream, subject_filter: ?[]const u8) u64 {
        const purged = self.store.purge(subject_filter);
        if (self.store.time(self.first_seq) == null) self.advanceFirstSeq();
        return purged;
    }

    /// Get stream info.
    pub fn info(self: *Stream) StreamInfo {
        return .{
            .config = self.config,
            .state = .{
                .messages = self.store.count(),
                .bytes = self.store.bytes(),
                .first_seq = if (self.store.count() > 0) self.first_seq else 0,
                .last_seq = self.next_seq - 1,
                .first_ts = self.first_ts,
                .last_ts = self.last_ts,
                .consumer_count = self.consumer_count,
            },
            .created_ns = self.created_ns,
        };
    }

    /// Drops the oldest until the limits hold.
    pub fn enforceRetention(self: *Stream) void {
        const oldest = if (self.config.max_age_ns > 0) self.clock() -| self.config.max_age_ns else std.math.minInt(i64);
        while (self.store.count() > 0) {
            const over = (self.config.max_msgs > 0 and self.store.count() > self.config.max_msgs) or
                (self.config.max_bytes > 0 and self.store.bytes() > self.config.max_bytes) or
                self.first_ts < oldest;
            if (!over or !self.deleteMessage(self.first_seq)) return;
        }
    }

    /// Remove expired entries from the dedup map.
    pub fn cleanupDedup(self: *Stream) void {
        self.expireDedup(self.clock());
    }

    fn expireDedup(self: *Stream, now_ns: i64) void {
        self.dedup_map.expire(now_ns -| self.config.duplicate_window_ns +| 1);
    }

    fn advanceFirstSeq(self: *Stream) void {
        self.first_ts = 0;
        if (self.store.count() == 0) {
            self.first_seq = self.next_seq;
            return;
        }
        while (self.first_seq < self.next_seq) {
            self.first_seq += 1;
            self.first_ts = self.store.time(self.first_seq) orelse continue;
            return;
        }
    }
};

pub fn getNowNs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) *| 1_000_000_000 +| ts.nsec;
}

fn ensureDir(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = std.c.mkdir(path_z.ptr, 0o700);
}

/// A name is a token of subjects and a directory.
pub fn validateStreamName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    for (name) |c| switch (c) {
        0...' ', 0x7f, '.', '*', '>', '$', '/', '\\' => return false,
        else => {},
    };
    return true;
}

// --- Tests ---

test "stream create and store message" {
    const allocator = std.testing.allocator;
    const subjects = [_][]const u8{"orders.>"};
    var stream = try Stream.init(allocator, .{
        .name = "ORDERS",
        .subjects = &subjects,
    });
    defer stream.deinit();

    const ack = try stream.storeMessage("orders.new", null, "order1", null);
    try std.testing.expectEqualStrings("ORDERS", ack.stream);
    try std.testing.expectEqual(@as(u64, 1), ack.seq);
    try std.testing.expect(!ack.duplicate);
}

test "stream get message by sequence" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "data1", null);
    _ = try stream.storeMessage("bar", null, "data2", null);

    const msg = stream.getMessage(1).?;
    try std.testing.expectEqualStrings("foo", msg.subject);
    try std.testing.expectEqualStrings("data1", msg.data);

    const msg2 = stream.getMessage(2).?;
    try std.testing.expectEqualStrings("data2", msg2.data);

    try std.testing.expect(stream.getMessage(99) == null);
}

test "stream get message by subject (last)" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "first", null);
    _ = try stream.storeMessage("foo", null, "second", null);

    const msg = stream.getMessageBySubject("foo").?;
    try std.testing.expectEqual(@as(u64, 2), msg.sequence);
    try std.testing.expectEqualStrings("second", msg.data);
}

test "stream delete message" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "data", null);
    try std.testing.expect(stream.deleteMessage(1));
    try std.testing.expect(stream.getMessage(1) == null);
    try std.testing.expect(!stream.deleteMessage(1));
}

test "stream purge all" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "a", null);
    _ = try stream.storeMessage("bar", null, "b", null);

    const purged = stream.purge(null);
    try std.testing.expectEqual(@as(u64, 2), purged);

    const si = stream.info();
    try std.testing.expectEqual(@as(u64, 0), si.state.messages);
}

test "stream purge by subject" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "a", null);
    _ = try stream.storeMessage("bar", null, "b", null);
    _ = try stream.storeMessage("foo", null, "c", null);

    const purged = stream.purge("foo");
    try std.testing.expectEqual(@as(u64, 2), purged);
    try std.testing.expectEqual(@as(u64, 1), stream.info().state.messages);
}

test "stream max_msgs retention" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{
        .name = "TEST",
        .max_msgs = 2,
    });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "a", null);
    _ = try stream.storeMessage("foo", null, "b", null);
    _ = try stream.storeMessage("foo", null, "c", null);

    try std.testing.expectEqual(@as(u64, 2), stream.info().state.messages);
    // First message should be gone
    try std.testing.expect(stream.getMessage(1) == null);
    try std.testing.expect(stream.getMessage(2) != null);
    try std.testing.expect(stream.getMessage(3) != null);
}

test "stream max_bytes retention" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{
        .name = "TEST",
        .max_bytes = 10,
    });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "12345", null); // 5 bytes
    _ = try stream.storeMessage("foo", null, "67890", null); // 5 bytes, total=10
    _ = try stream.storeMessage("foo", null, "abcde", null); // 5 bytes, over limit

    // Should have evicted first message
    try std.testing.expect(stream.getMessage(1) == null);
    try std.testing.expectEqual(@as(u64, 2), stream.info().state.messages);
}

test "stream deduplication" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{
        .name = "TEST",
        .duplicate_window_ns = 120_000_000_000,
    });
    defer stream.deinit();

    const ack1 = try stream.storeMessage("foo", null, "data", "msg-1");
    try std.testing.expectEqual(@as(u64, 1), ack1.seq);
    try std.testing.expect(!ack1.duplicate);

    // Same msg_id should be detected as duplicate
    const ack2 = try stream.storeMessage("foo", null, "data", "msg-1");
    try std.testing.expectEqual(@as(u64, 1), ack2.seq);
    try std.testing.expect(ack2.duplicate);

    // Different msg_id should succeed
    const ack3 = try stream.storeMessage("foo", null, "data2", "msg-2");
    try std.testing.expectEqual(@as(u64, 2), ack3.seq);
    try std.testing.expect(!ack3.duplicate);
}

test "stream info" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{ .name = "TEST" });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "hello", null);
    _ = try stream.storeMessage("bar", null, "world", null);

    const si = stream.info();
    try std.testing.expectEqualStrings("TEST", si.config.name);
    try std.testing.expectEqual(@as(u64, 2), si.state.messages);
    try std.testing.expectEqual(@as(u64, 1), si.state.first_seq);
    try std.testing.expectEqual(@as(u64, 2), si.state.last_seq);
}

test "stream discard new policy" {
    const allocator = std.testing.allocator;
    var stream = try Stream.init(allocator, .{
        .name = "TEST",
        .max_msgs = 2,
        .discard = .new,
    });
    defer stream.deinit();

    _ = try stream.storeMessage("foo", null, "a", null);
    _ = try stream.storeMessage("foo", null, "b", null);

    // Third message should be rejected
    const result = stream.storeMessage("foo", null, "c", null);
    try std.testing.expectError(error.MaxMsgsExceeded, result);
    try std.testing.expectEqual(@as(u64, 2), stream.info().state.messages);
}

test "validate stream name" {
    try std.testing.expect(validateStreamName("ORDERS"));
    try std.testing.expect(validateStreamName("my-stream"));
    try std.testing.expect(validateStreamName("stream_1"));
    try std.testing.expect(!validateStreamName(""));
    try std.testing.expect(!validateStreamName("bad name"));
    try std.testing.expect(!validateStreamName("bad.name"));
    try std.testing.expect(!validateStreamName("$bad"));
    try std.testing.expect(!validateStreamName("bad*"));
    try std.testing.expect(!validateStreamName("bad>"));
}

test "stream dedup cleanup" {
    const allocator = std.testing.allocator;
    var s = try Stream.init(allocator, .{
        .name = "TEST",
        .duplicate_window_ns = 1_000_000_000, // 1 second
    });
    defer s.deinit();

    // Store with msg_id
    const ack1 = try s.storeMessage("foo", null, "data1", "id-1");
    try std.testing.expect(!ack1.duplicate);

    // Duplicate within window should be detected
    const ack2 = try s.storeMessage("foo", null, "data1", "id-1");
    try std.testing.expect(ack2.duplicate);

    // Dedup map should have 1 entry
    try std.testing.expectEqual(@as(u32, 1), s.dedup_map.count());

    // cleanupDedup won't remove it yet (within window)
    s.cleanupDedup();
    try std.testing.expectEqual(@as(u32, 1), s.dedup_map.count());
}

test "stream with file store, opened again and deleted" {
    const allocator = std.testing.allocator;
    const dir = try @import("testing_scratch.zig").Scratch.init();
    defer dir.deinit();
    const config: StreamConfig = .{ .name = "TEST", .storage = .file };
    for (1..4) |seq| {
        const s = try Stream.initWithStoreDir(allocator, config, dir.path);
        defer s.deinit();
        const ack = try s.storeMessage("orders.new", null, "order", null);
        try std.testing.expectEqualStrings("TEST", ack.stream);
        try std.testing.expectEqual(seq, ack.seq);
        try std.testing.expectEqual(seq, s.info().state.messages);
        try std.testing.expectEqual(1, s.info().state.first_seq);
    }
    {
        const s = try Stream.initWithStoreDir(allocator, config, dir.path);
        defer s.deinit();
        try std.testing.expect(s.deleteMessage(3));
    }
    {
        const s = try Stream.initWithStoreDir(allocator, config, dir.path);
        defer s.deinit();
        try std.testing.expectEqual(4, (try s.storeMessage("orders.new", null, "order", null)).seq);
    }
    (try Stream.initWithStoreDir(allocator, config, dir.path)).destroy();
    const s = try Stream.initWithStoreDir(allocator, config, dir.path);
    defer s.deinit();
    try std.testing.expectEqual(0, s.info().state.messages);
}

test "a message is a duplicate after a restart too" {
    const dir = try @import("testing_scratch.zig").Scratch.init();
    defer dir.deinit();
    for (0..2) |round| {
        const s = try Stream.initWithStoreDir(std.testing.allocator, .{ .name = "TEST", .storage = .file }, dir.path);
        defer s.deinit();
        const ack = try s.storeMessage("a", "NATS/1.0\r\nNats-Msg-Id: one\r\n\r\n", "x", "one");
        try std.testing.expectEqual(round == 1, ack.duplicate);
        try std.testing.expectEqual(1, ack.seq);
    }
}

test "max_bytes on disk keeps what fits" {
    const dir = try @import("testing_scratch.zig").Scratch.init();
    defer dir.deinit();
    const s = try Stream.initWithStoreDir(std.testing.allocator, .{ .name = "TEST", .storage = .file, .max_bytes = 30 }, dir.path);
    defer s.deinit();
    for (0..20) |_| _ = try s.storeMessage("a", null, "1234567890", null);
    try std.testing.expectEqual(3, s.info().state.messages);
    try std.testing.expectError(error.MaxBytesExceeded, s.storeMessage("a", null, &@as([31]u8, @splat('x')), null));
    try std.testing.expectEqual(3, s.info().state.messages);
}

test "a stream keeps its configuration when that of its maker is gone" {
    const allocator = std.testing.allocator;
    var name = "ORDERS".*;
    var subject = "orders.>".*;
    var subjects = [_][]const u8{&subject};
    const s = try Stream.init(allocator, .{ .name = &name, .subjects = &subjects });
    defer s.deinit();
    @memset(&name, 'x');
    @memset(&subject, 'x');
    subjects[0] = "gone";
    try std.testing.expectEqualStrings("ORDERS", s.config.name);
    try std.testing.expectEqualStrings("orders.>", s.config.subjects[0]);
}

var test_now: i64 = 0;
fn testClock() i64 {
    return test_now;
}

test "age, at the greatest numbers too" {
    test_now = 100;
    const s = try Stream.init(std.testing.allocator, .{ .name = "S", .max_age_ns = 10, .duplicate_window_ns = 5 });
    defer s.deinit();
    s.clock = testClock;
    _ = try s.storeMessage("a", null, "1", "id");
    test_now = 104;
    try std.testing.expect((try s.storeMessage("a", null, "2", "id")).duplicate);
    test_now = 105;
    try std.testing.expect(!(try s.storeMessage("a", null, "2", "id")).duplicate);
    // A clock that goes back makes nothing older than what was before.
    test_now = 50;
    _ = try s.storeMessage("a", null, "3", null);
    try std.testing.expectEqual(105, s.store.time(3).?);
    test_now = 111;
    s.enforceRetention();
    try std.testing.expectEqual(2, s.first_seq);
    test_now = 116;
    s.enforceRetention();
    try std.testing.expectEqual(0, s.info().state.messages);
    try std.testing.expectEqual(3, s.info().state.last_seq);

    const max = std.math.maxInt(i64);
    const big = try Stream.init(std.testing.allocator, .{ .name = "B", .max_age_ns = max, .duplicate_window_ns = max, .max_bytes = max, .max_msgs = max, .max_msg_size = std.math.maxInt(i32) });
    defer big.deinit();
    _ = try big.storeMessage("a", null, "1", "id");
    try std.testing.expect((try big.storeMessage("a", null, "1", "id")).duplicate);
}

test "ids are forgotten in the order they came, and take little" {
    test_now = 0;
    const s = try Stream.init(std.testing.allocator, .{ .name = "S", .max_msgs = 1, .duplicate_window_ns = 100 });
    defer s.deinit();
    s.clock = testClock;
    const id = try std.testing.allocator.alloc(u8, 100_000);
    defer std.testing.allocator.free(id);
    @memset(id, 'i');
    for (0..5000) |i| {
        test_now = @intCast(i);
        std.mem.writeInt(u64, id[0..8], i, .little);
        _ = try s.storeMessage("a", null, "", id);
        try std.testing.expect(s.dedup_map.count() <= 100);
        try std.testing.expect(s.dedup_map.order.items.len <= 300);
    }
}

test "the first sequence follows what is deleted" {
    const s = try Stream.init(std.testing.allocator, .{ .name = "S" });
    defer s.deinit();
    for (0..6) |_| _ = try s.storeMessage("a.b", null, "x", null);
    try std.testing.expect(s.deleteMessage(2));
    try std.testing.expect(s.deleteMessage(1));
    try std.testing.expectEqual(3, s.info().state.first_seq);
    try std.testing.expectEqual(4, s.purge("a.*"));
    try std.testing.expectEqual(0, s.info().state.first_seq);
    const ack = try s.storeMessage("a", null, "x", null);
    try std.testing.expectEqual(7, ack.seq);
    try std.testing.expectEqual(7, s.info().state.first_seq);
}

test "a name cannot leave the store directory" {
    for ([_][]const u8{ "a/b", "/etc", "a\\b", "a\x00b", "..", "a\nb", &@as([256]u8, @splat('N')) }) |name|
        try std.testing.expect(!validateStreamName(name));
    try std.testing.expect(validateStreamName(&@as([255]u8, @splat('N'))));
}

test "retention that is not done is refused" {
    try std.testing.expectError(error.UnsupportedRetention, Stream.init(std.testing.allocator, .{ .name = "S", .retention = .work_queue }));
    try std.testing.expectError(error.UnsupportedRetention, Stream.init(std.testing.allocator, .{ .name = "S", .retention = .interest }));
}
