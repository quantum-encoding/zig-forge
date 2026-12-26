//! JetStream Coordinator
//!
//! Top-level coordinator for JetStream functionality. Manages streams
//! and consumers, intercepts publishes for message persistence, routes
//! acks to consumers, and provides account info.

const std = @import("std");
const NameMap = @import("hash.zig").NameMap;
const stream_mod = @import("stream.zig");
const trie_mod = @import("trie.zig");
const headers_mod = @import("headers.zig");
const consumer_mod = @import("consumer.zig");
const subject_mod = @import("subject.zig");
const Footprint = @import("store/store.zig").Footprint;

pub const JetStreamConfig = struct {
    domain: ?[]const u8 = null, // optional domain for multi-tenancy
    store_dir: ?[]const u8 = null, // directory for file-backed streams
    /// What all streams may take, the index of those on disk included; -1 = unlimited.
    max_memory: i64 = 1 << 30,
    max_storage: i64 = 16 << 30,
    max_streams: i32 = 1000,
    max_consumers: i32 = 10_000,
};

pub const AccountInfo = struct {
    memory: u64,
    storage: u64,
    streams: u32,
    consumers: u32,
    api_total: u64,
    api_errors: u64,
};

/// Of one stream. Each is compared with those of every other.
const max_subjects = 256;
/// As long as a control line can bring.
const max_subject_len = 4096;

pub const PushDelivery = struct {
    deliver_subject: []const u8,
    deliver_group: ?[]const u8,
    messages: std.ArrayListUnmanaged(consumer_mod.DeliveredMessage),
};

pub const JetStream = struct {
    streams: NameMap(*stream_mod.Stream),
    consumers: NameMap(*consumer_mod.Consumer), // key: "stream.consumer"
    subject_trie: trie_mod.SubjectTrie(*stream_mod.Stream),
    config: JetStreamConfig,
    api_total: u64,
    api_errors: u64,
    /// The sum of what was counted of each stream.
    used: Footprint = .{},
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: JetStreamConfig) !*JetStream {
        const js = try allocator.create(JetStream);
        errdefer allocator.destroy(js);
        js.* = .{
            .streams = .{},
            .consumers = .{},
            .subject_trie = try trie_mod.SubjectTrie(*stream_mod.Stream).init(allocator),
            .config = config,
            .api_total = 0,
            .api_errors = 0,
            .allocator = allocator,
        };
        return js;
    }

    pub fn deinit(self: *JetStream) void {
        // Free consumers first (they reference streams)
        var con_it = self.consumers.iterator();
        while (con_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
        }
        self.consumers.deinit(self.allocator);

        // Then free streams
        var it = self.streams.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.streams.deinit(self.allocator);
        self.subject_trie.deinit();
        self.allocator.destroy(self);
    }

    /// Create a new stream.
    pub fn createStream(self: *JetStream, config: stream_mod.StreamConfig) !*stream_mod.Stream {
        // Validate name
        if (!stream_mod.validateStreamName(config.name)) {
            return error.InvalidStreamName;
        }

        // Check for duplicate
        if (self.streams.get(config.name) != null) {
            return error.StreamNameExists;
        }

        // Check max streams
        if (self.config.max_streams > 0 and self.streams.count() >= @as(u32, @intCast(self.config.max_streams))) {
            return error.MaxStreamsExceeded;
        }

        if (config.subjects.len > max_subjects) return error.TooManySubjects;
        for (config.subjects, 0..) |subject, i| {
            if (subject.len > max_subject_len or !subject_mod.validPattern(subject)) return error.InvalidSubject;
            // Requests and answers of the API are no messages.
            const api = subject_mod.overlap(subject, "$JS.API.>") or subject_mod.overlap(subject, "$JS.ACK.>");
            if (std.mem.startsWith(u8, subject, "$JS.") or (api and !config.no_ack)) return error.InvalidSubject;
            for (config.subjects[0..i]) |other| if (subject_mod.overlap(subject, other)) return error.SubjectsOverlap;
            // A message would be kept by one of two streams only.
            var it = self.streams.valueIterator();
            while (it.next()) |other| for (other.*.config.subjects) |o| {
                if (subject_mod.overlap(subject, o)) return error.SubjectsOverlap;
            };
        }

        const stream = try stream_mod.Stream.initWithStoreDir(self.allocator, config, self.config.store_dir);
        errdefer stream.deinit();
        try self.streams.ensureUnusedCapacity(self.allocator, 1);
        var done: usize = 0;
        errdefer for (stream.config.subjects[0..done]) |subject| {
            _ = self.subject_trie.remove(subject, stream, &streamEql);
        };
        for (stream.config.subjects) |subject| {
            try self.subject_trie.insert(subject, stream);
            done += 1;
        }
        self.streams.putAssumeCapacity(stream.config.name, stream);
        self.count(stream);
        return stream;
    }

    /// Delete a stream by name, with its messages and consumers.
    pub fn deleteStream(self: *JetStream, name: []const u8) bool {
        const stream = self.streams.get(name) orelse return false;
        while (true) {
            var it = self.consumers.valueIterator();
            const consumer = while (it.next()) |c| {
                if (c.*.stream == stream) break c.*;
            } else break;
            std.debug.assert(self.deleteConsumer(name, consumer.name));
        }
        for (stream.config.subjects) |subject| {
            std.debug.assert(self.subject_trie.remove(subject, stream, &streamEql));
        }
        std.debug.assert(self.streams.remove(name));
        self.used.memory -= stream.counted.memory;
        self.used.storage -= stream.counted.storage;
        stream.destroy();
        return true;
    }

    fn count(self: *JetStream, stream: *stream_mod.Stream) void {
        const is = stream.store.footprint();
        self.used.memory = self.used.memory - stream.counted.memory + is.memory;
        self.used.storage = self.used.storage - stream.counted.storage + is.storage;
        stream.counted = is;
    }

    fn hasRoom(self: *const JetStream, stream: *const stream_mod.Stream, size: u64) bool {
        const file = stream.file_store_ptr != null;
        return (self.config.max_memory < 0 or self.used.memory +| (if (file) 0 else size) <= self.config.max_memory) and
            (self.config.max_storage < 0 or !file or self.used.storage +| size <= self.config.max_storage);
    }

    /// Get a stream by name.
    pub fn getStream(self: *JetStream, name: []const u8) ?*stream_mod.Stream {
        return self.streams.get(name);
    }

    // --- Consumer management ---

    /// Add a consumer to a stream. Returns the consumer pointer.
    pub fn addConsumer(self: *JetStream, stream_name: []const u8, config: consumer_mod.ConsumerConfig) !*consumer_mod.Consumer {
        const stream = self.getStream(stream_name) orelse return error.StreamNotFound;

        if (!consumer_mod.validateConsumerName(config.name)) {
            return error.InvalidConsumerName;
        }

        if (config.filter_subject) |f| if (f.len > max_subject_len or !subject_mod.validPattern(f)) return error.InvalidSubject;
        if (config.deliver_subject) |d| if (d.len > max_subject_len or !subject_mod.validLiteral(d) or std.mem.startsWith(u8, d, "$JS.")) return error.InvalidSubject;
        if (self.config.max_consumers > 0 and self.consumers.count() >= self.config.max_consumers) return error.TooManyConsumers;

        const key = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ stream_name, config.name });
        errdefer self.allocator.free(key);
        if (self.consumers.contains(key)) return error.ConsumerNameExists;
        try self.consumers.ensureUnusedCapacity(self.allocator, 1);
        const consumer = try consumer_mod.Consumer.init(self.allocator, config, stream, stream_name);
        self.consumers.putAssumeCapacity(key, consumer);
        stream.consumer_count += 1;
        if (consumer.isPush()) stream.push_count += 1;
        return consumer;
    }

    /// Delete a consumer by stream and consumer name.
    pub fn deleteConsumer(self: *JetStream, stream_name: []const u8, consumer_name: []const u8) bool {
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ stream_name, consumer_name }) catch return false;
        const removed = self.consumers.fetchRemove(key) orelse return false;
        const consumer = removed.value;
        consumer.stream.consumer_count -= 1;
        if (consumer.isPush()) consumer.stream.push_count -= 1;
        consumer.deinit();
        self.allocator.free(removed.key);
        return true;
    }

    /// Get a consumer by stream and consumer name.
    pub fn getConsumer(self: *JetStream, stream_name: []const u8, consumer_name: []const u8) ?*consumer_mod.Consumer {
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ stream_name, consumer_name }) catch return null;
        return self.consumers.get(key);
    }

    /// The stream that keeps messages with this subject.
    pub fn streamOf(self: *JetStream, subject: []const u8) ?*stream_mod.Stream {
        if (!subject_mod.validLiteral(subject)) return null;
        var matches: std.ArrayListUnmanaged(*stream_mod.Stream) = .empty;
        defer matches.deinit(self.allocator);
        self.subject_trie.match(subject, &matches) catch return null;
        return if (matches.items.len == 0) null else matches.items[0];
    }

    /// Store in the stream that wants this subject. Returns what to answer, as JSON: the PubAck,
    /// or why the message was not kept. Null if no stream wants it.
    pub fn interceptPublish(self: *JetStream, subject: []const u8, reply_to: ?[]const u8, hdrs: ?[]const u8, data: []const u8) ?[]const u8 {
        _ = reply_to;
        const stream = self.streamOf(subject) orelse return null;
        const msg_id = if (hdrs) |h| (headers_mod.Headers{ .raw = h }).get("Nats-Msg-Id") else null;
        const size = subject.len + data.len + if (hdrs) |h| h.len else 0;
        const result = if (self.hasRoom(stream, size)) stream.storeMessage(subject, hdrs, data, msg_id) else error.InsufficientResources;
        self.count(stream);
        const ack = result catch |err| return std.json.Stringify.valueAlloc(self.allocator, .{
            .@"error" = .{ .code = 503, .err_code = 10077, .description = @as([]const u8, switch (err) {
                error.InsufficientResources => "insufficient resources",
                error.MaxPayloadExceeded => "message size exceeds maximum allowed",
                error.MaxMsgsExceeded => "maximum messages exceeded",
                error.MaxBytesExceeded => "maximum bytes exceeded",
                else => "message could not be stored",
            }) },
            .stream = stream.config.name,
            .seq = 0,
        }, .{}) catch null;
        return (if (ack.duplicate)
            std.json.Stringify.valueAlloc(self.allocator, .{ .stream = ack.stream, .seq = ack.seq, .duplicate = true }, .{})
        else
            std.json.Stringify.valueAlloc(self.allocator, .{ .stream = ack.stream, .seq = ack.seq }, .{})) catch null;
    }

    /// Intercept an ack publish ($JS.ACK.*) and route to the appropriate consumer.
    /// Returns true if the ack was processed.
    pub fn interceptAck(self: *JetStream, subject: []const u8, payload: []const u8) bool {
        const meta = consumer_mod.parseAckSubject(subject) orelse return false;

        const consumer = self.getConsumer(meta.stream, meta.consumer) orelse return false;
        const ack_type = consumer_mod.parseAckPayload(payload);
        consumer.processAck(meta.stream_seq, ack_type);
        return true;
    }

    /// Get push consumers that should receive a newly stored message.
    /// Returns a list of PushDelivery items. Caller must free the list and each delivery's messages.
    pub fn getPushDeliveries(self: *JetStream, stream_name: []const u8, subject: []const u8) std.ArrayListUnmanaged(PushDelivery) {
        var deliveries: std.ArrayListUnmanaged(PushDelivery) = .empty;

        if ((self.getStream(stream_name) orelse return deliveries).push_count == 0) return deliveries;
        var it = self.consumers.iterator();
        while (it.next()) |entry| {
            const consumer = entry.value_ptr.*;
            if (!consumer.isPush()) continue;
            if (!std.mem.eql(u8, consumer.stream_name, stream_name)) continue;

            // Check filter subject
            if (consumer.config.filter_subject) |filter| {
                if (!consumer_mod.subjectMatches(filter, subject)) continue;
            }

            // Fetch one message for this push consumer
            var msgs = consumer.fetch(1) catch continue;
            if (msgs.items.len == 0) {
                msgs.deinit(self.allocator);
                continue;
            }

            deliveries.append(self.allocator, .{
                .deliver_subject = consumer.config.deliver_subject.?,
                .deliver_group = consumer.config.deliver_group,
                .messages = msgs,
            }) catch {
                consumer_mod.freeDeliveredMessages(&msgs, self.allocator);
                continue;
            };
        }

        return deliveries;
    }

    /// Periodic maintenance tick. Called from server's poll loop.
    /// Ack timeouts, retention by age, and what was stored reaches the disk.
    pub fn tick(self: *JetStream, now_ns: i64) void {
        // Check ack timeouts on all consumers
        var con_it = self.consumers.iterator();
        while (con_it.next()) |entry| {
            entry.value_ptr.*.checkAckTimeouts(now_ns);
        }

        var stream_it = self.streams.iterator();
        while (stream_it.next()) |entry| {
            const stream = entry.value_ptr.*;
            stream.enforceRetention();
            stream.cleanupDedup();
            stream.store.sync();
            self.count(stream);
        }
    }

    /// Get account-level info.
    pub fn accountInfo(self: *JetStream) AccountInfo {
        var total_memory: u64 = 0;
        var total_storage: u64 = 0;
        var it = self.streams.iterator();
        while (it.next()) |entry| {
            const s = entry.value_ptr.*;
            if (s.config.storage == .file) {
                total_storage += s.store.bytes();
            } else {
                total_memory += s.store.bytes();
            }
        }

        return .{
            .memory = total_memory,
            .storage = total_storage,
            .streams = self.streams.count(),
            .consumers = self.consumers.count(),
            .api_total = self.api_total,
            .api_errors = self.api_errors,
        };
    }

    /// Get the API prefix based on domain config.
    pub fn apiPrefix(self: *const JetStream) []const u8 {
        _ = self;
        return "$JS.API";
    }

    // --- Internal ---

    fn streamEql(a: *stream_mod.Stream, b: *stream_mod.Stream) bool {
        return a == b;
    }
};

// --- Tests ---

test "jetstream create stream" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"orders.>"};
    const stream = try js.createStream(.{
        .name = "ORDERS",
        .subjects = &subjects,
    });
    try std.testing.expectEqualStrings("ORDERS", stream.config.name);
    try std.testing.expectEqual(@as(u32, 1), js.streams.count());
}

test "jetstream create duplicate stream" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    const result = js.createStream(.{ .name = "TEST" });
    try std.testing.expectError(error.StreamNameExists, result);
}

test "jetstream create stream invalid name" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const result = js.createStream(.{ .name = "bad name" });
    try std.testing.expectError(error.InvalidStreamName, result);
}

test "jetstream delete stream" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    try std.testing.expect(js.deleteStream("TEST"));
    try std.testing.expectEqual(@as(u32, 0), js.streams.count());
    try std.testing.expect(!js.deleteStream("TEST"));
}

test "jetstream get stream" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    const stream = js.getStream("TEST").?;
    try std.testing.expectEqualStrings("TEST", stream.config.name);
    try std.testing.expect(js.getStream("MISSING") == null);
}

test "jetstream intercept publish" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"events.>"};
    _ = try js.createStream(.{
        .name = "EVENTS",
        .subjects = &subjects,
    });

    // Publish to matching subject
    const ack_json = js.interceptPublish("events.login", null, null, "user1");
    try std.testing.expect(ack_json != null);
    defer allocator.free(ack_json.?);

    // Should contain stream name and seq
    try std.testing.expect(std.mem.indexOf(u8, ack_json.?, "EVENTS") != null);
    try std.testing.expect(std.mem.indexOf(u8, ack_json.?, "\"seq\":1") != null);

    // Publish to non-matching subject
    const no_ack = js.interceptPublish("orders.new", null, null, "data");
    try std.testing.expect(no_ack == null);
}

test "jetstream account info" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{
        .name = "TEST",
        .subjects = &subjects,
    });

    _ = try stream.storeMessage("foo", null, "hello", null);

    const info = js.accountInfo();
    try std.testing.expectEqual(@as(u32, 1), info.streams);
    try std.testing.expect(info.memory > 0);
}

test "jetstream intercept with dedup" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    _ = try js.createStream(.{
        .name = "TEST",
        .subjects = &subjects,
    });

    const headers = "NATS/1.0\r\nNats-Msg-Id: dedup1\r\n\r\n";

    const ack1 = js.interceptPublish("foo", null, headers, "data");
    try std.testing.expect(ack1 != null);
    defer allocator.free(ack1.?);
    try std.testing.expect(std.mem.indexOf(u8, ack1.?, "duplicate") == null);

    const ack2 = js.interceptPublish("foo", null, headers, "data");
    try std.testing.expect(ack2 != null);
    defer allocator.free(ack2.?);
    try std.testing.expect(std.mem.indexOf(u8, ack2.?, "\"duplicate\":true") != null);
}

test "jetstream add consumer" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"orders.>"};
    _ = try js.createStream(.{
        .name = "ORDERS",
        .subjects = &subjects,
    });

    const consumer = try js.addConsumer("ORDERS", .{ .name = "processor" });
    try std.testing.expectEqualStrings("processor", consumer.name);
    try std.testing.expectEqual(@as(u32, 1), js.consumers.count());

    // Verify stream has consumer count
    const stream = js.getStream("ORDERS").?;
    try std.testing.expectEqual(@as(u32, 1), stream.consumer_count);
}

test "jetstream add consumer duplicate" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    _ = try js.addConsumer("TEST", .{ .name = "C1" });

    const result = js.addConsumer("TEST", .{ .name = "C1" });
    try std.testing.expectError(error.ConsumerNameExists, result);
}

test "jetstream delete consumer" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    _ = try js.addConsumer("TEST", .{ .name = "C1" });

    try std.testing.expect(js.deleteConsumer("TEST", "C1"));
    try std.testing.expectEqual(@as(u32, 0), js.consumers.count());
    try std.testing.expect(!js.deleteConsumer("TEST", "C1"));

    const stream = js.getStream("TEST").?;
    try std.testing.expectEqual(@as(u32, 0), stream.consumer_count);
}

test "jetstream delete stream removes consumers" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    _ = try js.addConsumer("TEST", .{ .name = "C1" });
    _ = try js.addConsumer("TEST", .{ .name = "C2" });
    try std.testing.expectEqual(@as(u32, 2), js.consumers.count());

    try std.testing.expect(js.deleteStream("TEST"));
    try std.testing.expectEqual(@as(u32, 0), js.consumers.count());
}

test "jetstream intercept ack" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{
        .name = "TEST",
        .subjects = &subjects,
    });
    _ = try stream.storeMessage("foo", null, "data1", null);

    const consumer = try js.addConsumer("TEST", .{ .name = "C1" });

    // Fetch a message
    var msgs = try consumer.fetch(1);
    defer consumer_mod.freeDeliveredMessages(&msgs, allocator);
    try std.testing.expectEqual(@as(usize, 1), msgs.items.len);
    try std.testing.expectEqual(@as(u64, 1), consumer.pending.count());

    // Intercept ack
    const ack_subject = msgs.items[0].ack_reply;
    try std.testing.expect(js.interceptAck(ack_subject, "+ACK"));
    try std.testing.expectEqual(@as(u64, 0), consumer.pending.count());
}

test "jetstream account info with consumers" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    _ = try js.addConsumer("TEST", .{ .name = "C1" });
    _ = try js.addConsumer("TEST", .{ .name = "C2" });

    const info = js.accountInfo();
    try std.testing.expectEqual(@as(u32, 1), info.streams);
    try std.testing.expectEqual(@as(u32, 2), info.consumers);
}

test "jetstream push consumer delivery" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"orders.>"};
    const stream = try js.createStream(.{
        .name = "ORDERS",
        .subjects = &subjects,
    });

    // Create a push consumer
    _ = try js.addConsumer("ORDERS", .{
        .name = "pusher",
        .deliver_subject = "my.delivery",
        .ack_policy = .explicit,
    });

    // Store a message
    _ = try stream.storeMessage("orders.new", null, "data1", null);

    // Get push deliveries
    var deliveries = js.getPushDeliveries("ORDERS", "orders.new");
    defer {
        for (deliveries.items) |*d| {
            consumer_mod.freeDeliveredMessages(&d.messages, allocator);
        }
        deliveries.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), deliveries.items.len);
    try std.testing.expectEqualStrings("my.delivery", deliveries.items[0].deliver_subject);
    try std.testing.expectEqual(@as(usize, 1), deliveries.items[0].messages.items.len);
}

test "jetstream tick ack timeout" {
    const allocator = std.testing.allocator;
    var js = try JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{
        .name = "TEST",
        .subjects = &subjects,
    });
    _ = try stream.storeMessage("foo", null, "data", null);

    const consumer = try js.addConsumer("TEST", .{
        .name = "C1",
        .ack_wait_ns = 1, // 1 nanosecond — will expire immediately
    });

    // Fetch a message
    var msgs = try consumer.fetch(1);
    consumer_mod.freeDeliveredMessages(&msgs, allocator);
    try std.testing.expectEqual(@as(u64, 1), consumer.pending.count());

    // Tick should detect ack timeout and queue redelivery
    js.tick(std.math.maxInt(i64));
    try std.testing.expect(consumer.redeliver.items.len > 0);
}

test "jetstream store_dir propagation" {
    const dir = try @import("testing_scratch.zig").Scratch.init();
    defer dir.deinit();
    const js = try JetStream.init(std.testing.allocator, .{ .store_dir = dir.path });
    defer js.deinit();
    const stream = try js.createStream(.{ .name = "FSTREAM", .storage = .file });
    try std.testing.expect(stream.file_store_ptr != null);
}

test "jetstream account info with storage" {
    const allocator = std.testing.allocator;
    const dir = try @import("testing_scratch.zig").Scratch.init();
    defer dir.deinit();
    var js = try JetStream.init(allocator, .{ .store_dir = dir.path });
    defer js.deinit();

    // Memory stream
    const mem_subj = [_][]const u8{"mem"};
    const mem_stream = try js.createStream(.{
        .name = "MEM",
        .subjects = &mem_subj,
    });
    _ = try mem_stream.storeMessage("mem", null, "hello", null);

    // File stream
    const file_subj = [_][]const u8{"file"};
    const file_stream = try js.createStream(.{
        .name = "FILE",
        .subjects = &file_subj,
        .storage = .file,
    });
    _ = try file_stream.storeMessage("file", null, "world", null);

    const info = js.accountInfo();
    try std.testing.expect(info.memory > 0);
    try std.testing.expect(info.storage > 0);
}

test "deleting a stream takes all of its consumers, whatever its name's length" {
    const allocator = std.testing.allocator;
    const js = try JetStream.init(allocator, .{});
    defer js.deinit();
    const name = &@as([255]u8, @splat('N'));
    _ = try js.createStream(.{ .name = name });
    _ = try js.createStream(.{ .name = "other" });
    _ = try js.addConsumer(name, .{ .name = &@as([255]u8, @splat('C')), .deliver_subject = "d" });
    _ = try js.addConsumer(name, .{ .name = "b" });
    _ = try js.addConsumer("other", .{ .name = "b" });
    try std.testing.expect(js.deleteStream(name));
    try std.testing.expectEqual(1, js.consumers.count());
    try std.testing.expect(js.getConsumer("other", "b") != null);
}

test "subjects that two streams would share, or that are the API's" {
    const js = try JetStream.init(std.testing.allocator, .{});
    defer js.deinit();
    _ = try js.createStream(.{ .name = "A", .subjects = &.{ "a.*", "b" } });
    for ([_][]const []const u8{ &.{"a.x"}, &.{"*.x"}, &.{ "c.*", "c.d" } }) |subjects|
        try std.testing.expectError(error.SubjectsOverlap, js.createStream(.{ .name = "B", .subjects = subjects }));
    for ([_][]const []const u8{ &.{">"}, &.{"$JS.API.>"}, &.{"a..b"}, &.{"x\ny"}, &.{""}, &.{"*.API.x"} }) |subjects|
        try std.testing.expectError(error.InvalidSubject, js.createStream(.{ .name = "B", .subjects = subjects }));
    try std.testing.expectEqual(1, js.streams.count());
    try std.testing.expect(js.deleteStream("A"));
    try std.testing.expectEqual(0, js.subject_trie.root.children.count());
}

test "what all streams take is limited, and why a message is not kept is said" {
    const allocator = std.testing.allocator;
    const js = try JetStream.init(allocator, .{ .max_memory = 100_000, .max_streams = 2, .max_consumers = 1 });
    defer js.deinit();
    _ = try js.createStream(.{ .name = "A", .subjects = &.{"a"} });
    _ = try js.createStream(.{ .name = "B", .subjects = &.{"b"}, .max_msgs = 1, .discard = .new, .max_msg_size = 5 });
    try std.testing.expectError(error.MaxStreamsExceeded, js.createStream(.{ .name = "C" }));
    _ = try js.addConsumer("A", .{ .name = "1" });
    try std.testing.expectError(error.TooManyConsumers, js.addConsumer("A", .{ .name = "2" }));
    const say = struct {
        fn say(j: *JetStream, subject: []const u8, data: []const u8, want: []const u8) !void {
            const answer = j.interceptPublish(subject, null, null, data).?;
            defer j.allocator.free(answer);
            if (std.mem.indexOf(u8, answer, want) == null) {
                std.debug.print("{s}\n", .{answer});
                return error.OtherAnswer;
            }
        }
    }.say;
    try say(js, "b", "x", "\"seq\":1");
    try say(js, "b", "x", "maximum messages exceeded");
    try say(js, "b", "123456", "message size exceeds maximum allowed");
    // Messages without content cost too.
    const n = for (0..5000) |i| {
        say(js, "a", "", "\"seq\"") catch unreachable;
        if (js.used.memory > 100_000) break i;
    } else return error.NoLimit;
    try std.testing.expect(n > 100);
    try say(js, "a", "", "insufficient resources");
    _ = js.getStream("A").?.purge(null);
    js.tick(0);
    try std.testing.expect(js.deleteStream("A"));
    try std.testing.expect(js.deleteStream("B"));
    try std.testing.expectEqual(Footprint{}, js.used);
}
