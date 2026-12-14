// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Response Management System for AI Providers
//! Handles storage, retrieval, and analysis of AI responses across all providers

const std = @import("std");
const common = @import("common.zig");

/// Pure Zig mutex using atomics (no libc)
const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    const MAX_SPIN: u32 = 1000;

    pub fn lock(self: *Mutex) void {
        var spin: u32 = 0;
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spin += 1;
            if (spin >= MAX_SPIN) {
                std.Thread.yield() catch {};
                spin = 0;
            }
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

/// Get current Unix timestamp in seconds (pure Zig via Io)
fn getCurrentTimestamp(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// Thread-safe response storage and management
pub const ResponseManager = struct {
    allocator: std.mem.Allocator,
    responses: std.ArrayList(StoredResponse),
    conversations: std.StringHashMap(ConversationData),
    mutex: Mutex = .{},

    pub fn init(allocator: std.mem.Allocator) ResponseManager {
        return .{
            .allocator = allocator,
            .responses = std.ArrayList(StoredResponse).empty,
            .conversations = std.StringHashMap(ConversationData).init(allocator),
        };
    }

    pub fn deinit(self: *ResponseManager) void {
        for (self.responses.items) |*response| {
            response.deinit();
        }
        self.responses.deinit(self.allocator);

        var it = self.conversations.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.conversations.deinit();
    }

    /// Store a response (thread-safe)
    pub fn storeResponse(
        self: *ResponseManager,
        io: std.Io,
        conversation_id: []const u8,
        request: Request,
        response: common.AIResponse,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Reserve every slot first so the appends after StoredResponse.init
        // cannot fail: the stored record and the conversation entry land
        // together or not at all.
        try self.responses.ensureUnusedCapacity(self.allocator, 1);
        try self.conversations.ensureUnusedCapacity(1);
        const owned_key: ?[]u8 = if (self.conversations.contains(conversation_id))
            null
        else
            try self.allocator.dupe(u8, conversation_id);
        errdefer if (owned_key) |k| self.allocator.free(k);

        const stored = try StoredResponse.init(
            self.allocator,
            io,
            conversation_id,
            request,
            response,
        );
        try self.responses.append(self.allocator, stored);

        const gop = try self.conversations.getOrPut(conversation_id);
        if (!gop.found_existing) {
            gop.key_ptr.* = owned_key.?;
            gop.value_ptr.* = ConversationData.init(self.allocator);
        }
        gop.value_ptr.addResponse(&stored);
    }

    /// Responses stored for a conversation, oldest first; null when there are
    /// none (or on allocation failure). The caller frees the returned slice
    /// with the manager's allocator. The records are shallow copies: their
    /// strings stay owned by the manager and live until `deinit`.
    pub fn getConversation(self: *ResponseManager, conversation_id: []const u8) ?[]const StoredResponse {
        self.mutex.lock();
        defer self.mutex.unlock();

        var results: std.ArrayList(StoredResponse) = .empty;
        defer results.deinit(self.allocator);

        for (self.responses.items) |response| {
            if (std.mem.eql(u8, response.conversation_id, conversation_id)) {
                results.append(self.allocator, response) catch return null;
            }
        }

        if (results.items.len == 0) return null;
        return results.toOwnedSlice(self.allocator) catch null;
    }

    /// Get conversation statistics
    pub fn getConversationStats(self: *ResponseManager, conversation_id: []const u8) ?ConversationStats {
        self.mutex.lock();
        defer self.mutex.unlock();

        const data = self.conversations.get(conversation_id) orelse return null;
        return data.stats;
    }

    /// Get all conversation IDs
    pub fn getAllConversationIds(self: *ResponseManager) ![][]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var ids: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (ids.items) |id| self.allocator.free(id);
            ids.deinit(self.allocator);
        }
        var it = self.conversations.keyIterator();
        while (it.next()) |key| {
            const id = try self.allocator.dupe(u8, key.*);
            errdefer self.allocator.free(id);
            try ids.append(self.allocator, id);
        }

        return ids.toOwnedSlice(self.allocator);
    }

    /// Export conversation to JSON
    pub fn exportConversationJson(
        self: *ResponseManager,
        conversation_id: []const u8,
        writer: anytype,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const data = self.conversations.get(conversation_id) orelse return error.ConversationNotFound;

        const id_json = try std.json.Stringify.valueAlloc(self.allocator, conversation_id, .{});
        defer self.allocator.free(id_json);
        try writer.writeAll("{\"conversation_id\":");
        try writer.writeAll(id_json);
        try writer.writeAll(",\"messages\":[");

        var first = true;
        for (self.responses.items) |*response| {
            if (!std.mem.eql(u8, response.conversation_id, conversation_id)) continue;

            if (!first) try writer.writeAll(",");
            first = false;

            try response.writeJson(writer);
        }

        try writer.writeAll("],\"stats\":");
        try data.stats.writeJson(writer);
        try writer.writeAll("}");
    }

    /// Export conversation to Markdown
    pub fn exportConversationMarkdown(
        self: *ResponseManager,
        conversation_id: []const u8,
        writer: anytype,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try writer.print("# Conversation: {s}\n\n", .{conversation_id});

        for (self.responses.items) |*response| {
            if (!std.mem.eql(u8, response.conversation_id, conversation_id)) continue;

            try writer.print("## {} - {s} ({s})\n\n", .{
                response.timestamp,
                response.response.metadata.provider,
                response.response.metadata.model,
            });

            try writer.print("**User:**\n```\n{s}\n```\n\n", .{response.request.prompt});
            try writer.print("**Assistant:**\n{s}\n\n", .{response.response.message.content});
            try writer.print("**Tokens:** {} in, {} out ({} total)\n\n", .{
                response.response.usage.input_tokens,
                response.response.usage.output_tokens,
                response.response.usage.total(),
            });
            try writer.writeAll("---\n\n");
        }
    }
};

/// A single stored request/response pair
pub const StoredResponse = struct {
    id: []const u8,
    conversation_id: []const u8,
    timestamp: i64,
    request: Request,
    response: common.AIResponse,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        conversation_id: []const u8,
        request: Request,
        response: common.AIResponse,
    ) !StoredResponse {
        const id = try common.generateId(allocator, io);
        errdefer allocator.free(id);
        const conv = try allocator.dupe(u8, conversation_id);
        errdefer allocator.free(conv);
        return .{
            .id = id,
            .conversation_id = conv,
            .timestamp = getCurrentTimestamp(io),
            .request = try request.clone(allocator),
            .response = response, // Ownership transferred
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *StoredResponse) void {
        self.allocator.free(self.id);
        self.allocator.free(self.conversation_id);
        self.request.deinit();
        self.response.deinit();
    }

    pub fn writeJson(self: *const StoredResponse, writer: anytype) !void {
        // Emit the whole record through std.json.Stringify (CLAUDE.md
        // anti-pattern #1). The previous hand-built JSON interpolated `id`,
        // `provider`, and `model` UNESCAPED via writer.print("\"{s}\""), so
        // any of those fields carrying a `"` / `\` / control char broke the
        // JSON or injected a sibling field; only `request`/`response` were
        // run through the escape helper. Stringify escapes every field.
        // Field order is preserved to keep the on-wire shape stable.
        const json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .id = self.id,
            .timestamp = self.timestamp,
            .provider = self.response.metadata.provider,
            .model = self.response.metadata.model,
            .request = self.request.prompt,
            .response = self.response.message.content,
            .input_tokens = self.response.usage.input_tokens,
            .output_tokens = self.response.usage.output_tokens,
        }, .{});
        defer self.allocator.free(json);
        try writer.writeAll(json);
    }
};

/// Request data to store
pub const Request = struct {
    prompt: []const u8,
    model: []const u8,
    config: common.RequestConfig,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Request) void {
        self.allocator.free(self.prompt);
        self.allocator.free(self.model);
    }

    pub fn clone(self: Request, allocator: std.mem.Allocator) !Request {
        const prompt = try allocator.dupe(u8, self.prompt);
        errdefer allocator.free(prompt);
        return .{
            .prompt = prompt,
            .model = try allocator.dupe(u8, self.model),
            .config = self.config,
            .allocator = allocator,
        };
    }
};

/// Aggregated conversation data
pub const ConversationData = struct {
    stats: ConversationStats,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ConversationData {
        return .{
            .stats = ConversationStats{},
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ConversationData) void {
        _ = self;
    }

    pub fn addResponse(self: *ConversationData, response: *const StoredResponse) void {
        self.stats.total_requests += 1;
        self.stats.total_input_tokens += response.response.usage.input_tokens;
        self.stats.total_output_tokens += response.response.usage.output_tokens;
        self.stats.total_execution_time_ms += response.response.metadata.execution_time_ms;
    }
};

/// Statistics for a conversation
pub const ConversationStats = struct {
    total_requests: u32 = 0,
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_execution_time_ms: u64 = 0,

    pub fn averageLatencyMs(self: ConversationStats) u64 {
        if (self.total_requests == 0) return 0;
        return self.total_execution_time_ms / self.total_requests;
    }

    pub fn totalTokens(self: ConversationStats) u64 {
        return self.total_input_tokens + self.total_output_tokens;
    }

    pub fn writeJson(self: ConversationStats, writer: anytype) !void {
        try writer.writeAll("{");
        try writer.print("\"total_requests\":{},", .{self.total_requests});
        try writer.print("\"total_input_tokens\":{},", .{self.total_input_tokens});
        try writer.print("\"total_output_tokens\":{},", .{self.total_output_tokens});
        try writer.print("\"total_execution_time_ms\":{},", .{self.total_execution_time_ms});
        try writer.print("\"average_latency_ms\":{}", .{self.averageLatencyMs()});
        try writer.writeAll("}");
    }
};

test "ResponseManager basic operations" {
    const allocator = std.testing.allocator;
    var io_threaded = std.Io.Threaded.init_single_threaded;
    const io = io_threaded.io();

    var manager = ResponseManager.init(allocator);
    defer manager.deinit();

    // Create test response
    const conv_id = "test-conv-1";
    const request = Request{
        .prompt = "Hello",
        .model = "test-model",
        .config = .{ .model = "test-model" },
        .allocator = allocator,
    };

    const response = common.AIResponse{
        .message = .{
            .id = try allocator.dupe(u8, "msg-1"),
            .role = .assistant,
            .content = try allocator.dupe(u8, "Hi there!"),
            .timestamp = getCurrentTimestamp(io),
            .allocator = allocator,
        },
        .usage = .{
            .input_tokens = 10,
            .output_tokens = 5,
        },
        .metadata = .{
            .model = try allocator.dupe(u8, "test-model"),
            .provider = try allocator.dupe(u8, "test"),
            .execution_time_ms = 100,
            .allocator = allocator,
        },
    };

    try manager.storeResponse(io, conv_id, request, response);

    // Get conversation stats
    const stats = manager.getConversationStats(conv_id);
    try std.testing.expect(stats != null);
    try std.testing.expectEqual(@as(u32, 1), stats.?.total_requests);
    try std.testing.expectEqual(@as(u64, 10), stats.?.total_input_tokens);
    try std.testing.expectEqual(@as(u64, 5), stats.?.total_output_tokens);
}

fn testResponse(allocator: std.mem.Allocator, content: []const u8, input_tokens: u32) !common.AIResponse {
    const id = try allocator.dupe(u8, "msg");
    errdefer allocator.free(id);
    const text = try allocator.dupe(u8, content);
    errdefer allocator.free(text);
    const model = try allocator.dupe(u8, "test-model");
    errdefer allocator.free(model);
    return .{
        .message = .{ .id = id, .role = .assistant, .content = text, .timestamp = 0, .allocator = allocator },
        .usage = .{ .input_tokens = input_tokens, .output_tokens = 1 },
        .metadata = .{
            .model = model,
            .provider = try allocator.dupe(u8, "test"),
            .execution_time_ms = 1,
            .allocator = allocator,
        },
    };
}

test "ResponseManager: getConversation, getAllConversationIds, exportConversationJson" {
    const allocator = std.testing.allocator;
    var io_threaded = std.Io.Threaded.init_single_threaded;
    const io = io_threaded.io();

    var manager = ResponseManager.init(allocator);
    defer manager.deinit();

    // A conversation id carrying JSON metacharacters must stay one string
    // value in the export, not close the field and add a sibling.
    const hostile_id = "c1\",\"injected\":true,\"x\":\"";
    const request = Request{ .prompt = "p", .model = "test-model", .config = .{ .model = "test-model" }, .allocator = allocator };

    try manager.storeResponse(io, hostile_id, request, try testResponse(allocator, "first", 3));
    try manager.storeResponse(io, "other", request, try testResponse(allocator, "elsewhere", 4));
    try manager.storeResponse(io, hostile_id, request, try testResponse(allocator, "second", 5));

    const records = manager.getConversation(hostile_id) orelse return error.TestExpectedRecords;
    defer allocator.free(records);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqualStrings("first", records[0].response.message.content);
    try std.testing.expectEqualStrings("second", records[1].response.message.content);
    try std.testing.expect(manager.getConversation("absent") == null);

    const ids = try manager.getAllConversationIds();
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 2), ids.len);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try manager.exportConversationJson(hostile_id, &out.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(hostile_id, root.get("conversation_id").?.string);
    try std.testing.expect(root.get("injected") == null);
    try std.testing.expectEqual(@as(usize, 2), root.get("messages").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 8), root.get("stats").?.object.get("total_input_tokens").?.integer);
}
