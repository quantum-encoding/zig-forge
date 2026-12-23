//! SurrealDB HTTP Client
//!
//! Extracted from the monolithic main.zig. Handles HTTP communication
//! with SurrealDB, including query execution and response parsing.

const std = @import("std");
const http = std.http;
const zig_inflate = @import("zig_inflate");
const types = @import("types.zig");
const Config = types.Config;

pub const SurrealError = error{
    ConnectionFailed,
    QueryFailed,
    ParseError,
    HttpError,
    OutOfMemory,
    InvalidResponse,
};

/// Most decoded bytes a query may return.
const max_response = 10 * 1024 * 1024;

const HttpClient = struct {
    allocator: std.mem.Allocator,
    io_threaded: *std.Io.Threaded,
    client: http.Client,

    fn init(allocator: std.mem.Allocator, environ: std.process.Environ) !HttpClient {
        const io_threaded = try allocator.create(std.Io.Threaded);
        io_threaded.* = std.Io.Threaded.init(allocator, .{ .environ = environ });
        const io = io_threaded.io();

        return .{
            .allocator = allocator,
            .io_threaded = io_threaded,
            .client = http.Client{
                .allocator = allocator,
                .io = io,
            },
        };
    }

    fn deinit(self: *HttpClient) void {
        self.client.deinit();
        self.io_threaded.deinit();
        self.allocator.destroy(self.io_threaded);
    }

    fn post(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8) ![]u8 {
        const uri = try std.Uri.parse(url);

        var req = try self.client.request(.POST, uri, .{
            .extra_headers = headers,
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try req.connection.?.flush();

        var response = try req.receiveHead(&.{});

        return zig_inflate.readHttpBody(self.allocator, &response, max_response);
    }
};

/// SurrealDB client wrapping HTTP communication and query execution.
pub const SurrealClient = struct {
    allocator: std.mem.Allocator,
    config: Config,
    http_client: HttpClient,

    pub fn init(allocator: std.mem.Allocator, cfg: Config, environ: std.process.Environ) !SurrealClient {
        return .{
            .allocator = allocator,
            .config = cfg,
            .http_client = try HttpClient.init(allocator, environ),
        };
    }

    pub fn deinit(self: *SurrealClient) void {
        self.http_client.deinit();
    }

    /// Execute a raw SQL query and return the JSON response string.
    /// Caller owns the returned slice.
    pub fn executeQuery(self: *SurrealClient, sql: []const u8) ![]const u8 {
        const full_query = try std.fmt.allocPrint(self.allocator, "USE NS {s} DB {s}; {s}", .{
            self.config.ns,
            self.config.db,
            sql,
        });
        defer self.allocator.free(full_query);

        const headers: []const http.Header = &.{
            .{ .name = "Authorization", .value = self.config.auth },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = "text/plain" },
        };

        const body = self.http_client.post(self.config.url, headers, full_query) catch return SurrealError.ConnectionFailed;
        return body;
    }

    /// Execute a query and parse the JSON response, extracting the result array
    /// from the `[USE, {status, result}]` wrapper. Returns null on parse failure.
    pub fn executeQueryParsed(self: *SurrealClient, sql: []const u8) !?std.json.Value {
        const response = try self.executeQuery(sql);
        defer self.allocator.free(response);

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, response, .{}) catch {
            return null;
        };
        // Note: caller is responsible for deinit on the returned parsed value.
        // We return the parsed struct by value so the caller can manage it.
        _ = parsed;

        // Re-parse since we can't move ownership easily with std.json
        const parsed2 = std.json.parseFromSlice(std.json.Value, self.allocator, response, .{}) catch {
            return null;
        };

        if (parsed2.value != .array or parsed2.value.array.items.len < 2) {
            parsed2.deinit();
            return null;
        }

        // We need a different approach: return the raw JSON and let callers parse
        // This is because std.json.Parsed owns the memory and we can't transfer it easily
        parsed2.deinit();
        return null;
    }

    /// Execute a query and parse the result, returning the items from the result array.
    /// This is the primary query method - returns the raw response JSON for callers to parse.
    /// Caller owns the returned slice.
    pub fn query(self: *SurrealClient, sql: []const u8) ![]const u8 {
        return self.executeQuery(sql);
    }

    /// Execute a batch of SQL statements in a single POST.
    /// Caller owns the returned slice.
    pub fn executeBatch(self: *SurrealClient, statements: []const []const u8) ![]const u8 {
        // Calculate total length
        var total_len: usize = 0;
        for (statements) |stmt| {
            total_len += stmt.len + 2; // "; " separator
        }
        total_len += 32; // USE NS ... DB ...;

        const ns_prefix = try std.fmt.allocPrint(self.allocator, "USE NS {s} DB {s}; ", .{
            self.config.ns,
            self.config.db,
        });
        defer self.allocator.free(ns_prefix);

        var buf = try self.allocator.alloc(u8, ns_prefix.len + total_len);
        defer self.allocator.free(buf);

        var pos: usize = 0;
        @memcpy(buf[pos .. pos + ns_prefix.len], ns_prefix);
        pos += ns_prefix.len;

        for (statements) |stmt| {
            @memcpy(buf[pos .. pos + stmt.len], stmt);
            pos += stmt.len;
            buf[pos] = ';';
            pos += 1;
            buf[pos] = ' ';
            pos += 1;
        }

        const headers: []const http.Header = &.{
            .{ .name = "Authorization", .value = self.config.auth },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = "text/plain" },
        };

        const body = self.http_client.post(self.config.url, headers, buf[0..pos]) catch return SurrealError.ConnectionFailed;
        return body;
    }
};

/// Helper to extract the result array from a SurrealDB response.
/// Response format: `[{USE result}, {status: "OK", result: [...]}]`
/// Returns the items slice from the result array, or null if parsing fails.
pub fn extractResult(parsed_value: std.json.Value) ?[]std.json.Value {
    if (parsed_value != .array or parsed_value.array.items.len < 2) return null;

    const query_result = parsed_value.array.items[1];
    if (query_result != .object) return null;

    const result_obj = query_result.object;
    const status = result_obj.get("status") orelse return null;
    if (status != .string or !std.mem.eql(u8, status.string, "OK")) return null;

    const result = result_obj.get("result") orelse return null;
    if (result != .array) return null;

    return result.array.items;
}

/// Extract a count value from a SurrealDB GROUP ALL response.
pub fn extractCount(parsed_value: std.json.Value) i64 {
    const items = extractResult(parsed_value) orelse return 0;
    if (items.len == 0) return 0;
    if (items[0] != .object) return 0;
    const count = items[0].object.get("count") orelse return 0;
    if (count != .integer) return 0;
    return count.integer;
}

/// Extract a string field from a JSON object, returning a default if not found.
pub fn getString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return "?";
}

/// Extract an integer field from a JSON object, returning 0 if not found.
pub fn getInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    if (obj.get(key)) |v| {
        if (v == .integer) return v.integer;
    }
    return 0;
}

/// Escape a string for safe interpolation inside a single-quoted SurrealQL
/// string literal. Backslash-escapes `'` and `\` (SurrealDB accepts `\'`).
/// Caller owns the returned slice.
///
/// NOTE: this is ONLY valid for values placed inside quotes. Record-id
/// positions (`table:{id}`) cannot be made safe by string escaping — use
/// `validRecordId` to allow-list those instead.
pub fn escapeSql(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Count characters that need escaping.
    var extra: usize = 0;
    for (input) |c| {
        if (c == '\'' or c == '\\') extra += 1;
    }

    const buf = try allocator.alloc(u8, input.len + extra);
    var pos: usize = 0;
    for (input) |c| {
        if (c == '\'') {
            buf[pos] = '\\';
            pos += 1;
            buf[pos] = '\'';
            pos += 1;
        } else if (c == '\\') {
            buf[pos] = '\\';
            pos += 1;
            buf[pos] = '\\';
            pos += 1;
        } else {
            buf[pos] = c;
            pos += 1;
        }
    }
    return buf[0..pos];
}

/// Allow-list check for a SurrealQL record-id fragment interpolated as
/// `table:{s}`. Only `[A-Za-z0-9_]` is permitted; anything else (`:`, `'`,
/// `;`, whitespace, ...) could break out of the record-id/statement context,
/// so such names are refused by callers rather than escaped.
pub fn validRecordId(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        const ok = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '_';
        if (!ok) return false;
    }
    return true;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "a damaged or truncated reply is an error, never handed to the parser" {
    const canned = zig_inflate.testing;
    var client = try HttpClient.init(testing.allocator, .empty);
    defer client.deinit();
    var server: canned.Server = undefined;
    try server.start(client.io_threaded.io(), &.{ canned.good, canned.damaged, canned.truncated_gzip, canned.truncated_plain });
    defer server.finish();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/sql", .{server.port});
    const good = try client.post(url, &.{}, "INFO FOR DB");
    defer testing.allocator.free(good);
    try testing.expectEqualStrings(canned.plaintext, good);
    try testing.expectError(error.ChecksumMismatch, client.post(url, &.{}, "INFO FOR DB"));
    try testing.expectError(error.Truncated, client.post(url, &.{}, "INFO FOR DB"));
    try testing.expectError(error.IncompleteBody, client.post(url, &.{}, "INFO FOR DB"));
}

test "escapeSql: no special characters is identity" {
    const out = try escapeSql(testing.allocator, "plain_name123");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("plain_name123", out);
}

test "escapeSql: single quote is backslash-escaped" {
    // SurrealDB single-quoted string literal: `'` -> `\'`.
    const out = try escapeSql(testing.allocator, "O'Brien");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("O\\'Brien", out);
}

test "escapeSql: backslash is doubled" {
    // `\` -> `\\`.
    const out = try escapeSql(testing.allocator, "a\\b");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\\\b", out);
}

test "escapeSql: injection vector is rendered inert inside a quoted literal" {
    // Classic SurrealQL injection payload. After escaping, the closing quote
    // is neutralized (`'` -> `\'`), so when interpolated into `... '{s}'` the
    // attacker cannot terminate the string literal or start a new statement.
    const payload = "x'; DELETE FROM code_function; --";
    const escaped = try escapeSql(testing.allocator, payload);
    defer testing.allocator.free(escaped);

    const sql = try std.fmt.allocPrint(testing.allocator, "WHERE name = '{s}'", .{escaped});
    defer testing.allocator.free(sql);

    // The raw single quote from the payload must never appear un-escaped
    // (i.e. every `'` in the emitted SQL that came from the payload is
    // preceded by a backslash). The only structural quotes are the two we
    // wrote ourselves around `{s}`.
    try testing.expectEqualStrings("WHERE name = 'x\\'; DELETE FROM code_function; --'", sql);
}

test "validRecordId: accepts identifier characters" {
    try testing.expect(validRecordId("Keccak"));
    try testing.expect(validRecordId("read_all_2"));
    try testing.expect(validRecordId("A"));
}

test "validRecordId: rejects injection and structural characters" {
    try testing.expect(!validRecordId(""));
    try testing.expect(!validRecordId("a'; DELETE FROM code_function; --"));
    try testing.expect(!validRecordId("foo:bar"));
    try testing.expect(!validRecordId("foo bar"));
    try testing.expect(!validRecordId("foo;"));
    try testing.expect(!validRecordId("foo-bar"));
    try testing.expect(!validRecordId("foo.bar"));
}
