//! JetStream JSON API Handler
//!
//! Routes $JS.API.* subjects to handlers. Parses JSON requests
//! and formats JSON responses for JetStream admin operations.
//! Handles both stream and consumer CRUD.

const std = @import("std");
const NameMap = @import("hash.zig").NameMap;
const jetstream_mod = @import("jetstream.zig");
const stream_mod = @import("stream.zig");
const consumer_mod = @import("consumer.zig");
const Stream = stream_mod.Stream;
const Consumer = consumer_mod.Consumer;

/// Streams or consumers in one answer; `offset` asks for the next ones.
const page = 256;
const page_bytes = 1 << 20;

pub const JsApiHandler = struct {
    js: *jetstream_mod.JetStream,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, js: *jetstream_mod.JetStream) JsApiHandler {
        return .{ .js = js, .allocator = allocator };
    }

    /// Handle a JetStream API request. Returns response JSON (caller must free).
    /// Returns null if the subject is not a recognized JS API subject.
    pub fn handleRequest(self: *JsApiHandler, subject: []const u8, data: []const u8) ?[]u8 {
        self.js.api_total += 1;

        const response = self.dispatch(subject, data) catch |err| {
            self.js.api_errors += 1;
            const code, const text = describe(err);
            return self.errorResponse(code, text);
        };
        return response;
    }

    fn dispatch(self: *JsApiHandler, subject: []const u8, data: []const u8) ![]u8 {
        // --- Account Info ---
        if (std.mem.eql(u8, subject, "$JS.API.INFO")) {
            return self.handleAccountInfo();
        }

        // --- Stream endpoints ---

        if (startsWith(subject, "$JS.API.STREAM.CREATE.")) {
            const name = subject["$JS.API.STREAM.CREATE.".len..];
            return self.handleStreamCreate(name, data);
        }
        if (startsWith(subject, "$JS.API.STREAM.DELETE.")) {
            const name = subject["$JS.API.STREAM.DELETE.".len..];
            return self.handleStreamDelete(name);
        }
        if (startsWith(subject, "$JS.API.STREAM.INFO.")) {
            const name = subject["$JS.API.STREAM.INFO.".len..];
            return self.handleStreamInfo(name);
        }
        if (startsWith(subject, "$JS.API.STREAM.PURGE.")) {
            const name = subject["$JS.API.STREAM.PURGE.".len..];
            return self.handleStreamPurge(name, data);
        }
        if (startsWith(subject, "$JS.API.STREAM.MSG.GET.")) {
            const name = subject["$JS.API.STREAM.MSG.GET.".len..];
            return self.handleStreamMsgGet(name, data);
        }
        if (startsWith(subject, "$JS.API.STREAM.MSG.DELETE.")) {
            const name = subject["$JS.API.STREAM.MSG.DELETE.".len..];
            return self.handleStreamMsgDelete(name, data);
        }
        if (std.mem.eql(u8, subject, "$JS.API.STREAM.LIST")) {
            return self.listResponse(Stream, self.js.streams, null, "streams", data, false);
        }
        if (std.mem.eql(u8, subject, "$JS.API.STREAM.NAMES")) {
            return self.listResponse(Stream, self.js.streams, null, "streams", data, true);
        }

        // --- Consumer endpoints ---

        for ([_][]const u8{ "$JS.API.CONSUMER.CREATE.", "$JS.API.CONSUMER.DURABLE.CREATE." }) |prefix| {
            if (!startsWith(subject, prefix)) continue;
            const parts = splitFirst(subject[prefix.len..], '.') orelse return error.Unsupported;
            // Clients may put the filter behind the name.
            const name = splitFirst(parts.rest, '.') orelse return self.handleConsumerCreate(parts.first, parts.rest, null, data);
            return self.handleConsumerCreate(parts.first, name.first, name.rest, data);
        }
        if (startsWith(subject, "$JS.API.CONSUMER.DELETE.")) {
            const rest = subject["$JS.API.CONSUMER.DELETE.".len..];
            if (splitFirst(rest, '.')) |parts| {
                return self.handleConsumerDelete(parts.first, parts.rest);
            }
            return error.BadRequest;
        }
        if (startsWith(subject, "$JS.API.CONSUMER.INFO.")) {
            const rest = subject["$JS.API.CONSUMER.INFO.".len..];
            if (splitFirst(rest, '.')) |parts| {
                return self.handleConsumerInfo(parts.first, parts.rest);
            }
            return error.BadRequest;
        }
        if (startsWith(subject, "$JS.API.CONSUMER.LIST.")) {
            const stream_name = subject["$JS.API.CONSUMER.LIST.".len..];
            return self.listResponse(Consumer, self.js.consumers, self.js.getStream(stream_name) orelse return error.StreamNotFound, "consumers", data, false);
        }
        if (startsWith(subject, "$JS.API.CONSUMER.NAMES.")) {
            const stream_name = subject["$JS.API.CONSUMER.NAMES.".len..];
            return self.listResponse(Consumer, self.js.consumers, self.js.getStream(stream_name) orelse return error.StreamNotFound, "consumers", data, true);
        }

        return error.UnknownRequest;
    }

    // --- Stream handlers ---

    fn handleAccountInfo(self: *JsApiHandler) ![]u8 {
        const info = self.js.accountInfo();
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "io.nats.jetstream.api.v1.account_info_response",
            .memory = info.memory,
            .storage = info.storage,
            .streams = info.streams,
            .consumers = info.consumers,
            .api = .{ .total = info.api_total, .errors = info.api_errors },
        }, .{});
    }

    fn parse(self: *JsApiHandler, comptime T: type, data: []const u8) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, self.allocator, if (data.len == 0) "{}" else data, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidRequest,
        };
    }

    fn handleStreamCreate(self: *JsApiHandler, name: []const u8, data: []const u8) ![]u8 {
        const parsed = try self.parse(StreamRequest, data);
        defer parsed.deinit();
        return self.streamInfoResponse(try self.js.createStream(try parsed.value.config(name)));
    }

    fn handleStreamDelete(self: *JsApiHandler, name: []const u8) ![]u8 {
        if (!self.js.deleteStream(name)) return error.StreamNotFound;
        return std.json.Stringify.valueAlloc(self.allocator, .{ .success = true }, .{});
    }

    fn handleStreamInfo(self: *JsApiHandler, name: []const u8) ![]u8 {
        const stream = self.js.getStream(name) orelse return error.StreamNotFound;
        return self.streamInfoResponse(stream);
    }

    fn handleStreamPurge(self: *JsApiHandler, name: []const u8, data: []const u8) ![]u8 {
        const stream = self.js.getStream(name) orelse return error.StreamNotFound;
        const parsed = try self.parse(struct { filter: ?[]const u8 = null, seq: ?u64 = null, keep: ?u64 = null }, data);
        defer parsed.deinit();
        // More would go than was asked for.
        if (parsed.value.seq != null or parsed.value.keep != null) return error.Unsupported;
        const purged = stream.purge(parsed.value.filter);
        return std.json.Stringify.valueAlloc(self.allocator, .{ .success = true, .purged = purged }, .{});
    }

    fn handleStreamMsgGet(self: *JsApiHandler, name: []const u8, data: []const u8) ![]u8 {
        const stream = self.js.getStream(name) orelse return error.StreamNotFound;
        const parsed = try self.parse(struct { last_by_subj: ?[]const u8 = null, seq: ?u64 = null }, data);
        defer parsed.deinit();
        const msg = if (parsed.value.last_by_subj) |subject|
            stream.getMessageBySubject(subject)
        else
            stream.getMessage(parsed.value.seq orelse return error.InvalidRequest);
        defer if (msg) |m| m.release(stream.allocator);
        return self.storedMessageResponse(msg orelse return error.MessageNotFound);
    }

    fn handleStreamMsgDelete(self: *JsApiHandler, name: []const u8, data: []const u8) ![]u8 {
        const stream = self.js.getStream(name) orelse return error.StreamNotFound;
        const parsed = try self.parse(struct { seq: ?u64 = null }, data);
        defer parsed.deinit();
        if (!stream.deleteMessage(parsed.value.seq orelse return error.InvalidRequest)) return error.MessageNotFound;
        return std.json.Stringify.valueAlloc(self.allocator, .{ .success = true }, .{});
    }

    /// One page of what `of` has, all of it or that of one stream.
    fn listResponse(self: *JsApiHandler, comptime T: type, of: NameMap(*T), stream: ?*Stream, field: []const u8, data: []const u8, names: bool) ![]u8 {
        const parsed = try self.parse(struct { offset: u64 = 0 }, data);
        defer parsed.deinit();
        const offset = parsed.value.offset;
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("offset");
        try jw.write(offset);
        try jw.objectField("limit");
        try jw.write(page);
        try jw.objectField(field);
        try jw.beginArray();
        var total: u64 = 0;
        var given: u64 = 0;
        var it = of.valueIterator();
        while (it.next()) |x| {
            if (T == Consumer) if (x.*.stream != stream) continue;
            total += 1;
            if (total <= offset or given == page or buf.written().len > page_bytes) continue;
            given += 1;
            if (names) try jw.write(if (T == Consumer) x.*.name else x.*.config.name) else if (T == Consumer) try writeConsumerInfo(&jw, x.*) else try writeStreamInfo(&jw, x.*);
        }
        try jw.endArray();
        try jw.objectField("total");
        try jw.write(total);
        try jw.endObject();
        return buf.toOwnedSlice();
    }

    // --- Consumer handlers ---

    fn handleConsumerCreate(self: *JsApiHandler, stream_name: []const u8, consumer_name: []const u8, filter: ?[]const u8, data: []const u8) ![]u8 {
        // Official clients put the configuration into a field of its own.
        const outer = try self.parse(struct { config: ?std.json.Value = null }, data);
        defer outer.deinit();
        const parsed = if (outer.value.config) |inner|
            std.json.parseFromValue(ConsumerRequest, self.allocator, inner, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidRequest,
            }
        else
            try self.parse(ConsumerRequest, data);
        defer parsed.deinit();
        const config = try parsed.value.config(consumer_name);
        if (filter) |f| if (!std.mem.eql(u8, f, config.filter_subject orelse "")) return error.BadRequest;
        return self.consumerInfoResponse(try self.js.addConsumer(stream_name, config));
    }

    fn handleConsumerDelete(self: *JsApiHandler, stream_name: []const u8, consumer_name: []const u8) ![]u8 {
        if (!self.js.deleteConsumer(stream_name, consumer_name)) return error.ConsumerNotFound;
        return std.json.Stringify.valueAlloc(self.allocator, .{ .success = true }, .{});
    }

    fn handleConsumerInfo(self: *JsApiHandler, stream_name: []const u8, consumer_name: []const u8) ![]u8 {
        return self.consumerInfoResponse(self.js.getConsumer(stream_name, consumer_name) orelse return error.ConsumerNotFound);
    }

    // --- Response formatters ---

    fn streamInfoResponse(self: *JsApiHandler, stream: *stream_mod.Stream) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
        try writeStreamInfo(&jw, stream);
        return self.allocator.dupe(u8, buf.written());
    }

    fn consumerInfoResponse(self: *JsApiHandler, consumer: *consumer_mod.Consumer) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
        try writeConsumerInfo(&jw, consumer);
        return self.allocator.dupe(u8, buf.written());
    }

    fn storedMessageResponse(self: *JsApiHandler, msg: @import("store/store.zig").StoredMessage) ![]u8 {
        const encoder = std.base64.standard.Encoder;
        const data = try self.allocator.alloc(u8, encoder.calcSize(msg.data.len));
        defer self.allocator.free(data);
        const headers = msg.headers orelse "";
        const hdrs = try self.allocator.alloc(u8, encoder.calcSize(headers.len));
        defer self.allocator.free(hdrs);
        var ts_buf: [40]u8 = undefined;
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .message = .{
                .subject = msg.subject,
                .seq = msg.sequence,
                .time = formatTime(&ts_buf, msg.timestamp_ns),
                .hdrs = if (headers.len > 0) encoder.encode(hdrs, headers) else null,
                .data = encoder.encode(data, msg.data),
            },
        }, .{ .emit_null_optional_fields = false });
    }

    /// `code` is a class, as of HTTP; clients decide by it.
    fn errorResponse(self: *JsApiHandler, err_code: u32, description: []const u8) ?[]u8 {
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .@"error" = .{ .code = @as(u32, switch (err_code) {
                10_014, 10_037, 10_059 => 404,
                10_000, 10_052 => 500,
                else => 400,
            }), .err_code = err_code, .description = description },
        }, .{}) catch null;
    }

    fn describe(err: anyerror) struct { u32, []const u8 } {
        return switch (err) {
            error.InvalidRequest => .{ 10_025, "invalid JSON" },
            error.NameMismatch => .{ 10_056, "stream name in subject does not match request" },
            error.StreamNotFound => .{ 10_059, "stream not found" },
            error.StreamNameExists => .{ 10_058, "stream name already in use" },
            error.InvalidStreamName => .{ 10_059, "stream name is invalid" },
            error.MaxStreamsExceeded => .{ 10_027, "maximum number of streams reached" },
            error.SubjectsOverlap => .{ 10_065, "subjects overlap with an existing stream" },
            error.InvalidSubject => .{ 10_052, "subject is invalid" },
            error.TooManySubjects => .{ 10_052, "too many subjects" },
            error.UnsupportedRetention, error.UnsupportedDeliverPolicy, error.Unsupported => .{ 10_052, "not supported by this server" },
            error.CorruptStore => .{ 10_052, "the stream's file is not one of this server's" },
            error.StoreInUse => .{ 10_052, "the stream's directory is in use" },
            error.StoreFailed => .{ 10_052, "the stream's file could not be opened" },
            error.ConsumerNotFound => .{ 10_014, "consumer not found" },
            error.ConsumerNameExists => .{ 10_148, "consumer name already in use" },
            error.InvalidConsumerName => .{ 10_153, "consumer name is invalid" },
            error.TooManyConsumers => .{ 10_026, "maximum consumers limit reached" },
            error.MessageNotFound => .{ 10_037, "no message found" },
            error.UnknownRequest => .{ 10_000, "unknown JetStream API subject" },
            error.BadRequest => .{ 10_003, "bad request" },
            else => .{ 10_000, "internal error" },
        };
    }
};

// --- Stream/consumer JSON writers (shared by single + list response handlers) ---

fn writeStreamInfo(jw: *std.json.Stringify, stream: *stream_mod.Stream) !void {
    const si = stream.info();
    try jw.beginObject();
    try jw.objectField("config");
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(si.config.name);
    try jw.objectField("subjects");
    try jw.beginArray();
    for (si.config.subjects) |s| try jw.write(s);
    try jw.endArray();
    try jw.objectField("retention");
    try jw.write(retentionStr(si.config.retention));
    try jw.objectField("max_msgs");
    try jw.write(si.config.max_msgs);
    try jw.objectField("max_bytes");
    try jw.write(si.config.max_bytes);
    try jw.objectField("max_age");
    try jw.write(si.config.max_age_ns);
    try jw.objectField("storage");
    try jw.write(storageStr(si.config.storage));
    try jw.objectField("discard");
    try jw.write(discardStr(si.config.discard));
    try jw.objectField("duplicate_window");
    try jw.write(si.config.duplicate_window_ns);
    try jw.objectField("no_ack");
    try jw.write(si.config.no_ack);
    try jw.endObject();

    try jw.objectField("state");
    try jw.beginObject();
    try jw.objectField("messages");
    try jw.write(si.state.messages);
    try jw.objectField("bytes");
    try jw.write(si.state.bytes);
    try jw.objectField("first_seq");
    try jw.write(si.state.first_seq);
    try jw.objectField("last_seq");
    try jw.write(si.state.last_seq);
    try jw.objectField("consumer_count");
    try jw.write(si.state.consumer_count);
    try jw.endObject();

    var created_buf: [40]u8 = undefined;
    try jw.objectField("created");
    try jw.write(formatTime(&created_buf, si.created_ns));
    try jw.endObject();
}

fn writeConsumerInfo(jw: *std.json.Stringify, consumer: *consumer_mod.Consumer) !void {
    const ci = consumer.info();
    try jw.beginObject();
    try jw.objectField("stream_name");
    try jw.write(ci.stream_name);
    try jw.objectField("name");
    try jw.write(ci.name);

    try jw.objectField("config");
    try jw.beginObject();
    try jw.objectField("deliver_policy");
    try jw.write(deliverPolicyStr(ci.config.deliver_policy));
    try jw.objectField("ack_policy");
    try jw.write(ackPolicyStr(ci.config.ack_policy));
    try jw.objectField("ack_wait");
    try jw.write(ci.config.ack_wait_ns);
    try jw.objectField("max_deliver");
    try jw.write(ci.config.max_deliver);
    try jw.objectField("max_ack_pending");
    try jw.write(ci.config.max_ack_pending);
    try jw.objectField("filter_subject");
    try jw.write(if (ci.config.filter_subject) |fs| fs else "");
    if (ci.config.deliver_subject) |ds| {
        try jw.objectField("deliver_subject");
        try jw.write(ds);
    }
    if (ci.config.deliver_group) |dg| {
        try jw.objectField("deliver_group");
        try jw.write(dg);
    }
    try jw.endObject();

    try jw.objectField("delivered");
    try jw.beginObject();
    try jw.objectField("stream_seq");
    try jw.write(ci.state.delivered.stream_seq);
    try jw.objectField("consumer_seq");
    try jw.write(ci.state.delivered.consumer_seq);
    try jw.endObject();
    try jw.objectField("ack_floor");
    try jw.beginObject();
    try jw.objectField("stream_seq");
    try jw.write(ci.state.ack_floor.stream_seq);
    try jw.objectField("consumer_seq");
    try jw.write(ci.state.ack_floor.consumer_seq);
    try jw.endObject();
    try jw.objectField("num_ack_pending");
    try jw.write(ci.state.num_ack_pending);
    try jw.objectField("num_redelivered");
    try jw.write(ci.state.num_redelivered);
    try jw.objectField("num_pending");
    try jw.write(ci.state.num_pending);

    var created_buf: [40]u8 = undefined;
    try jw.objectField("created");
    try jw.write(formatTime(&created_buf, ci.created_ns));
    try jw.endObject();
}

/// RFC 3339, UTC.
fn formatTime(buf: *[40]u8, ns: i64) []const u8 {
    const t: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(ns, std.time.ns_per_s))) };
    const day = t.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = t.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}Z", .{
        day.year,                     month.month.numeric(),                           month.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(), @as(u64, @intCast(@mod(ns, std.time.ns_per_s))),
    }) catch "";
}

// --- Requests ---

const StreamRequest = struct {
    name: ?[]const u8 = null,
    subjects: []const []const u8 = &.{},
    retention: enum { limits, interest, workqueue } = .limits,
    max_msgs: i64 = -1,
    max_bytes: i64 = -1,
    max_age: i64 = 0,
    max_msg_size: i32 = -1,
    storage: stream_mod.StorageType = .file,
    no_ack: bool = false,
    discard: stream_mod.DiscardPolicy = .old,
    duplicate_window: i64 = 120_000_000_000,

    fn config(r: StreamRequest, name: []const u8) !stream_mod.StreamConfig {
        if (r.name) |n| if (n.len > 0 and !std.mem.eql(u8, n, name)) return error.NameMismatch;
        return .{
            .name = name,
            .subjects = r.subjects,
            .retention = switch (r.retention) {
                .limits => .limits,
                .interest => .interest,
                .workqueue => .work_queue,
            },
            // 0 is what clients send for a field that nobody set.
            .max_msgs = if (r.max_msgs == 0) -1 else r.max_msgs,
            .max_bytes = if (r.max_bytes == 0) -1 else r.max_bytes,
            .max_age_ns = r.max_age,
            .max_msg_size = if (r.max_msg_size == 0) -1 else r.max_msg_size,
            .storage = r.storage,
            .no_ack = r.no_ack,
            .discard = r.discard,
            .duplicate_window_ns = if (r.duplicate_window == 0) (StreamRequest{}).duplicate_window else r.duplicate_window,
        };
    }
};

const ConsumerRequest = struct {
    durable_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    deliver_subject: ?[]const u8 = null,
    deliver_group: ?[]const u8 = null,
    deliver_policy: consumer_mod.DeliverPolicy = .all,
    opt_start_seq: ?u64 = null,
    filter_subject: ?[]const u8 = null,
    ack_policy: consumer_mod.AckPolicy = .explicit,
    ack_wait: i64 = 30_000_000_000,
    max_deliver: i64 = -1,
    max_ack_pending: i64 = 1000,
    max_waiting: i64 = 512,
    headers_only: bool = false,

    fn config(r: ConsumerRequest, name: []const u8) !consumer_mod.ConsumerConfig {
        if (r.headers_only) return error.Unsupported;
        const some = struct {
            fn some(text: ?[]const u8) ?[]const u8 {
                return if ((text orelse return null).len > 0) text else null;
            }
        }.some;
        return .{
            .name = name,
            .durable_name = some(r.durable_name),
            .description = some(r.description),
            .deliver_subject = some(r.deliver_subject),
            .deliver_group = some(r.deliver_group),
            .deliver_policy = r.deliver_policy,
            .opt_start_seq = r.opt_start_seq,
            .filter_subject = some(r.filter_subject),
            .ack_policy = r.ack_policy,
            .ack_wait_ns = if (r.ack_wait == 0) (ConsumerRequest{}).ack_wait else r.ack_wait,
            .max_deliver = if (r.max_deliver == 0) -1 else r.max_deliver,
            .max_ack_pending = if (r.max_ack_pending == 0) (ConsumerRequest{}).max_ack_pending else r.max_ack_pending,
            .max_waiting = r.max_waiting,
            .headers_only = r.headers_only,
        };
    }
};

// --- Formatting helpers ---

fn retentionStr(r: stream_mod.RetentionPolicy) []const u8 {
    return switch (r) {
        .limits => "limits",
        .interest => "interest",
        .work_queue => "workqueue",
    };
}

fn storageStr(s: stream_mod.StorageType) []const u8 {
    return switch (s) {
        .memory => "memory",
        .file => "file",
    };
}

fn discardStr(d: stream_mod.DiscardPolicy) []const u8 {
    return switch (d) {
        .old => "old",
        .new => "new",
    };
}

fn deliverPolicyStr(dp: consumer_mod.DeliverPolicy) []const u8 {
    return switch (dp) {
        .all => "all",
        .last => "last",
        .new => "new",
        .by_start_sequence => "by_start_sequence",
        .by_start_time => "by_start_time",
        .last_per_subject => "last_per_subject",
    };
}

fn ackPolicyStr(ap: consumer_mod.AckPolicy) []const u8 {
    return switch (ap) {
        .none => "none",
        .all => "all",
        .explicit => "explicit",
    };
}

fn startsWith(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.mem.eql(u8, haystack[0..prefix.len], prefix);
}

const SplitResult = struct { first: []const u8, rest: []const u8 };

fn splitFirst(s: []const u8, delim: u8) ?SplitResult {
    for (s, 0..) |c, i| {
        if (c == delim) return .{ .first = s[0..i], .rest = s[i + 1 ..] };
    }
    return null;
}

// --- Tests ---

test "js_api account info" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.INFO", "").?;
    defer allocator.free(resp);

    try std.testing.expect(std.mem.indexOf(u8, resp, "\"streams\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"memory\":0") != null);
}

test "js_api stream create" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest(
        "$JS.API.STREAM.CREATE.ORDERS",
        "{\"subjects\":[\"orders.>\"]}",
    ).?;
    defer allocator.free(resp);

    try std.testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"ORDERS\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"messages\":0") != null);
}

test "js_api stream create duplicate" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const resp1 = handler.handleRequest("$JS.API.STREAM.CREATE.TEST", "{}").?;
    defer allocator.free(resp1);

    const resp2 = handler.handleRequest("$JS.API.STREAM.CREATE.TEST", "{}").?;
    defer allocator.free(resp2);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"err_code\":10058") != null);
}

test "js_api stream info" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const cr = handler.handleRequest("$JS.API.STREAM.CREATE.TEST", "{}").?;
    defer allocator.free(cr);

    const resp = handler.handleRequest("$JS.API.STREAM.INFO.TEST", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"TEST\"") != null);
}

test "js_api stream info not found" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.STREAM.INFO.MISSING", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"err_code\":10059") != null);
}

test "js_api stream delete" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const cr = handler.handleRequest("$JS.API.STREAM.CREATE.TEST", "{}").?;
    defer allocator.free(cr);

    const resp = handler.handleRequest("$JS.API.STREAM.DELETE.TEST", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"success\":true") != null);

    const resp2 = handler.handleRequest("$JS.API.STREAM.INFO.TEST", "").?;
    defer allocator.free(resp2);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"err_code\":10059") != null);
}

test "js_api stream purge" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{ .name = "TEST", .subjects = &subjects });
    _ = try stream.storeMessage("foo", null, "data1", null);
    _ = try stream.storeMessage("foo", null, "data2", null);

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.STREAM.PURGE.TEST", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"purged\":2") != null);
}

test "js_api stream names" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "A" });
    _ = try js.createStream(.{ .name = "B" });

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.STREAM.NAMES", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"total\":2") != null);
}

test "js_api stream msg get by seq" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{ .name = "TEST", .subjects = &subjects });
    _ = try stream.storeMessage("foo", null, "hello", null);

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.STREAM.MSG.GET.TEST", "{\"seq\":1}").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"subject\":\"foo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"seq\":1") != null);
}

test "js_api stream msg delete" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    const subjects = [_][]const u8{"foo"};
    const stream = try js.createStream(.{ .name = "TEST", .subjects = &subjects });
    _ = try stream.storeMessage("foo", null, "hello", null);

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.STREAM.MSG.DELETE.TEST", "{\"seq\":1}").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"success\":true") != null);
}

test "js_api unknown subject" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.UNKNOWN", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"err_code\":10000") != null);
}

test "js_api consumer create" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "ORDERS" });

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest(
        "$JS.API.CONSUMER.CREATE.ORDERS.processor",
        "{\"ack_policy\":\"explicit\"}",
    ).?;
    defer allocator.free(resp);

    try std.testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"processor\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"stream_name\":\"ORDERS\"") != null);
}

test "js_api consumer create duplicate" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });

    var handler = JsApiHandler.init(allocator, js);
    const resp1 = handler.handleRequest("$JS.API.CONSUMER.CREATE.TEST.C1", "{}").?;
    defer allocator.free(resp1);

    const resp2 = handler.handleRequest("$JS.API.CONSUMER.CREATE.TEST.C1", "{}").?;
    defer allocator.free(resp2);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"err_code\":10148") != null);
}

test "js_api consumer info" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });

    var handler = JsApiHandler.init(allocator, js);
    const cr = handler.handleRequest("$JS.API.CONSUMER.CREATE.TEST.C1", "{}").?;
    defer allocator.free(cr);

    const resp = handler.handleRequest("$JS.API.CONSUMER.INFO.TEST.C1", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"C1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"ack_policy\":\"explicit\"") != null);
}

test "js_api consumer delete" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });

    var handler = JsApiHandler.init(allocator, js);
    const cr = handler.handleRequest("$JS.API.CONSUMER.CREATE.TEST.C1", "{}").?;
    defer allocator.free(cr);

    const resp = handler.handleRequest("$JS.API.CONSUMER.DELETE.TEST.C1", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"success\":true") != null);

    const resp2 = handler.handleRequest("$JS.API.CONSUMER.INFO.TEST.C1", "").?;
    defer allocator.free(resp2);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"err_code\":10014") != null);
}

test "js_api consumer names" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });
    _ = try js.addConsumer("TEST", .{ .name = "A" });
    _ = try js.addConsumer("TEST", .{ .name = "B" });

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest("$JS.API.CONSUMER.NAMES.TEST", "").?;
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"total\":2") != null);
}

test "js_api consumer create with deliver_subject" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();

    _ = try js.createStream(.{ .name = "TEST" });

    var handler = JsApiHandler.init(allocator, js);
    const resp = handler.handleRequest(
        "$JS.API.CONSUMER.CREATE.TEST.push1",
        "{\"deliver_subject\":\"my.delivery\",\"deliver_group\":\"workers\"}",
    ).?;
    defer allocator.free(resp);

    try std.testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"push1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"deliver_subject\":\"my.delivery\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"deliver_group\":\"workers\"") != null);
}

test "js_api gives a message whole" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();
    const stream = try js.createStream(.{ .name = "TEST", .subjects = &.{"foo"} });
    _ = try stream.storeMessage("foo", "NATS/1.0\r\n\r\n", "hello", null);
    var handler = JsApiHandler.init(allocator, js);
    for ([_][]const u8{ "{\"seq\":1}", "{\"last_by_subj\":\"foo\"}" }) |body| {
        const resp = handler.handleRequest("$JS.API.STREAM.MSG.GET.TEST", body).?;
        defer allocator.free(resp);
        // From base64(1).
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"hdrs\":\"TkFUUy8xLjANCg0K\",\"data\":\"aGVsbG8=\"") != null);
    }
}

test "js_api lists in pages" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();
    var name: [8]u8 = undefined;
    for (0..page + 10) |i| _ = try js.createStream(.{ .name = try std.fmt.bufPrint(&name, "S{d}", .{i}) });
    var handler = JsApiHandler.init(allocator, js);
    for ([_][]const u8{ "", "{\"offset\":256}", "{\"offset\":18446744073709551615}" }, [_]usize{ page, 10, 0 }) |body, want| {
        const resp = handler.handleRequest("$JS.API.STREAM.LIST", body).?;
        defer allocator.free(resp);
        try std.testing.expectEqual(want, std.mem.count(u8, resp, "\"config\""));
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"total\":266") != null);
    }
}

test "js_api refuses what it would not do" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();
    _ = try js.createStream(.{ .name = "TEST" });
    var handler = JsApiHandler.init(allocator, js);
    for ([_][2][]const u8{
        .{ "$JS.API.STREAM.CREATE.W", "{\"retention\":\"workqueue\"}" },
        .{ "$JS.API.CONSUMER.CREATE.TEST.c", "{\"deliver_policy\":\"last_per_subject\"}" },
        .{ "$JS.API.CONSUMER.CREATE.TEST.c", "{\"headers_only\":true}" },
        .{ "$JS.API.STREAM.PURGE.TEST", "{\"keep\":5}" },
    }) |case| {
        const resp = handler.handleRequest(case[0], case[1]).?;
        defer allocator.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "not supported") != null);
    }
}

test "a request that fails is counted once, answered or not" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();
    for ([_]usize{ std.math.maxInt(usize), 0 }) |fail_at| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_at });
        var handler = JsApiHandler.init(failing.allocator(), js);
        if (handler.handleRequest("$JS.API.NOTHING", "")) |resp| failing.allocator().free(resp);
        try std.testing.expectEqual(js.api_total, js.api_errors);
    }
    try std.testing.expectEqual(2, js.api_total);
}

test "times as RFC 3339 writes them" {
    var buf: [40]u8 = undefined;
    // From date(1).
    try std.testing.expectEqualStrings("2026-12-26T17:05:04.035240940Z", formatTime(&buf, 1798304704035240940));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000000000Z", formatTime(&buf, 0));
    _ = formatTime(&buf, std.math.maxInt(i64));
    _ = formatTime(&buf, std.math.minInt(i64));
}

test "js_api consumer create with its filter in the subject" {
    const allocator = std.testing.allocator;
    var js = try jetstream_mod.JetStream.init(allocator, .{});
    defer js.deinit();
    _ = try js.createStream(.{ .name = "TEST" });
    var handler = JsApiHandler.init(allocator, js);
    for ([_][3][]const u8{
        .{ "$JS.API.CONSUMER.CREATE.TEST.a.x.y", "{\"config\":{\"filter_subject\":\"x.y\"}}", "\"name\":\"a\"" },
        .{ "$JS.API.CONSUMER.DURABLE.CREATE.TEST.b", "{}", "\"name\":\"b\"" },
        .{ "$JS.API.CONSUMER.CREATE.TEST.c.x.y", "{\"config\":{\"filter_subject\":\"x.z\"}}", "bad request" },
        .{ "$JS.API.CONSUMER.CREATE.TEST", "{}", "not supported" },
    }) |case| {
        const resp = handler.handleRequest(case[0], case[1]).?;
        defer allocator.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, case[2]) != null);
    }
}

test "js_api takes 0 for not set" {
    const s = try (StreamRequest{ .max_msgs = 0, .max_bytes = 0, .max_msg_size = 0, .duplicate_window = 0 }).config("S");
    try std.testing.expectEqualDeep(try (StreamRequest{}).config("S"), s);
    const c = try (ConsumerRequest{ .ack_wait = 0, .max_deliver = 0, .max_ack_pending = 0 }).config("c");
    try std.testing.expectEqualDeep(try (ConsumerRequest{}).config("c"), c);
}
