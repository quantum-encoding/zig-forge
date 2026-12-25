//! Metadata, and the fields of a call's header that carry something of gRPC's own.

const std = @import("std");
const Field = @import("http2").Field;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// A name with other characters than a-z, 0-9, "-", "_" and ".", one that belongs to gRPC
    /// or HTTP, or a value that is not printable ASCII and whose name does not end in "-bin".
    InvalidMetadata,
    OutOfMemory,
};

/// In one header. Commas would otherwise make many times more of it than HTTP/2 lets through.
const max_entries = 1024;

/// Names in lower case. The value of a name that ends in "-bin" is any octets: base64 is for
/// the wire alone.
pub const Entry = struct { name: []const u8, value: []const u8 };

pub fn isBinary(name: []const u8) bool {
    return std.mem.endsWith(u8, name, "-bin");
}

/// Names that are not metadata, whoever sends them.
fn isReserved(name: []const u8) bool {
    if (name.len == 0 or name[0] == ':' or std.mem.startsWith(u8, name, "grpc-")) return true;
    for ([_][]const u8{ "content-type", "te", "content-length", "host", "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade" }) |r| {
        if (std.mem.eql(u8, name, r)) return true;
    }
    return false;
}

/// Appends `entries` as HTTP fields.
pub fn encode(arena: Allocator, out: *std.ArrayList(Field), entries: []const Entry) Error!void {
    for (entries) |e| {
        if (isReserved(e.name)) return error.InvalidMetadata;
        for (e.name) |c| switch (c) {
            'a'...'z', '0'...'9', '-', '_', '.' => {},
            else => return error.InvalidMetadata,
        };
        var value = e.value;
        if (isBinary(e.name)) {
            const b64 = std.base64.standard_no_pad.Encoder;
            value = b64.encode(try arena.alloc(u8, b64.calcSize(e.value.len)), e.value);
        } else {
            for (value) |c| if (c < 0x20 or c > 0x7e) return error.InvalidMetadata;
            if (value.len > 0 and (value[0] == ' ' or value[value.len - 1] == ' ')) return error.InvalidMetadata;
        }
        try out.append(arena, .{ .name = e.name, .value = value });
    }
}

/// The metadata among `fields`, copied. A binary value that is not base64 is an error; several
/// may stand in one field, separated by commas.
pub fn decode(arena: Allocator, fields: []const Field) Error![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (fields) |f| {
        if (isReserved(f.name)) continue;
        const name = try arena.dupe(u8, f.name);
        if (!isBinary(f.name)) {
            try out.append(arena, .{ .name = name, .value = try arena.dupe(u8, f.value) });
            continue;
        }
        var parts = std.mem.splitScalar(u8, f.value, ',');
        while (parts.next()) |part| if (out.items.len == max_entries) return error.InvalidMetadata else try out.append(arena, .{ .name = name, .value = try unbase64(arena, std.mem.trim(u8, part, " \t")) });
    }
    return out.items;
}

/// With padding or without.
fn unbase64(arena: Allocator, s: []const u8) Error![]const u8 {
    const text = std.mem.trimEnd(u8, s, "=");
    if (s.len - text.len > 2 or (s.len != text.len and s.len % 4 != 0)) return error.InvalidMetadata;
    const d = std.base64.standard_no_pad.Decoder;
    const out = try arena.alloc(u8, d.calcSizeForSlice(text) catch return error.InvalidMetadata);
    d.decode(out, text) catch return error.InvalidMetadata;
    return out;
}

/// The value of the first entry with this name.
pub fn get(entries: []const Entry, name: []const u8) ?[]const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e.value;
    return null;
}

pub fn field(fields: []const Field, name: []const u8) ?[]const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
    return null;
}

/// "application/grpc", alone or with "+proto" or parameters. Other encodings of messages than
/// protobuf's are not for us.
pub fn isGrpc(content_type: []const u8) bool {
    const base = "application/grpc";
    if (content_type.len < base.len or !std.ascii.eqlIgnoreCase(content_type[0..base.len], base)) return false;
    var rest = content_type[base.len..];
    if (rest.len >= 6 and std.ascii.eqlIgnoreCase(rest[0..6], "+proto")) rest = rest[6..];
    return rest.len == 0 or rest[0] == ';';
}

/// `grpc-timeout`: at most 8 digits and a unit. Rounded up, never to 0.
pub fn formatTimeout(buf: *[9]u8, ms: u64) []const u8 {
    const units = [_]struct { u8, u64 }{ .{ 'm', 1 }, .{ 'S', 1000 }, .{ 'M', 60_000 }, .{ 'H', 3_600_000 } };
    for (units) |u| {
        const n = ms / u[1] + @intFromBool(ms % u[1] != 0);
        if (n <= 99_999_999) return std.fmt.bufPrint(buf, "{d}{c}", .{ n, u[0] }) catch "0m";
    }
    return "99999999H";
}

/// In milliseconds, rounded up. Null if it is not a timeout.
pub fn parseTimeout(s: []const u8) ?u64 {
    if (s.len < 2 or s.len > 9) return null;
    var n: u64 = 0;
    for (s[0 .. s.len - 1]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return switch (s[s.len - 1]) {
        'H' => n * 3_600_000,
        'M' => n * 60_000,
        'S' => n * 1000,
        'm' => n,
        'u' => (n + 999) / 1000,
        'n' => (n + 999_999) / 1_000_000,
        else => null,
    };
}

const testing = std.testing;

test "timeouts" {
    var buf: [9]u8 = undefined;
    for ([_]struct { u64, []const u8 }{ .{ 0, "0m" }, .{ 1, "1m" }, .{ 99_999_999, "99999999m" }, .{ 100_000_000, "100000S" }, .{ 100_000_001, "100001S" }, .{ std.math.maxInt(u64), "99999999H" } }) |c|
        try testing.expectEqualStrings(c[1], formatTimeout(&buf, c[0]));
    for ([_]struct { []const u8, ?u64 }{
        .{ "1H", 3_600_000 }, .{ "2M", 120_000 }, .{ "3S", 3000 }, .{ "4m", 4 },    .{ "1u", 1 },     .{ "1n", 1 },            .{ "0n", 0 },     .{ "99999999H", 359_999_996_400_000 },
        .{ "", null },        .{ "S", null },     .{ "5", null },  .{ "1s", null }, .{ "-1S", null }, .{ "123456789S", null }, .{ "1 S", null },
    }) |c| try testing.expectEqual(c[1], parseTimeout(c[0]));
}

test "binary metadata, padded or not, several in one field" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The value of the interop test custom_metadata: 0xababab.
    const got = try decode(arena, &.{
        .{ .name = "x-grpc-test-echo-trailing-bin", .value = "q6ur" }, .{ .name = "a-bin", .value = "AA==, AAE" },
        .{ .name = "grpc-status", .value = "0" },                      .{ .name = "plain", .value = "x, y" },
    });
    try testing.expectEqual(4, got.len);
    try testing.expectEqualSlices(u8, "\xab\xab\xab", got[0].value);
    try testing.expectEqualSlices(u8, "\x00", got[1].value);
    try testing.expectEqualSlices(u8, "\x00\x01", got[2].value);
    try testing.expectEqualStrings("x, y", got[3].value);
    for ([_][]const u8{ "A", "AA=", "AA===", "A*==", "AAAA====" }) |bad|
        try testing.expectError(error.InvalidMetadata, decode(arena, &.{.{ .name = "a-bin", .value = bad }}));
    const commas: [1024]u8 = @splat(',');
    try testing.expectEqual(1024, (try decode(arena, &.{.{ .name = "a-bin", .value = commas[1..] }})).len);
    try testing.expectError(error.InvalidMetadata, decode(arena, &.{.{ .name = "a-bin", .value = &commas }}));

    var out: std.ArrayList(Field) = .empty;
    try encode(arena, &out, &.{.{ .name = "a-bin", .value = "\x00" }});
    try testing.expectEqualStrings("AA", out.items[0].value);
    for ([_]Entry{ .{ .name = "grpc-x", .value = "" }, .{ .name = "A", .value = "" }, .{ .name = "", .value = "" }, .{ .name = ":path", .value = "/" }, .{ .name = "te", .value = "x" }, .{ .name = "a b", .value = "" }, .{ .name = "a", .value = "x\r\nb: c" }, .{ .name = "a", .value = "\xc3\xa9" }, .{ .name = "a", .value = " x" } }) |bad|
        try testing.expectError(error.InvalidMetadata, encode(arena, &out, &.{bad}));
}

test isGrpc {
    for ([_][]const u8{ "application/grpc", "application/grpc+proto", "application/grpc;v=1", "Application/GRPC+proto; x" }) |s| try testing.expect(isGrpc(s));
    for ([_][]const u8{ "", "application/grpc-web", "application/grpc+json", "application/grpcx", "text/html" }) |s| try testing.expect(!isGrpc(s));
}
