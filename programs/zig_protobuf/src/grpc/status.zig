//! Status codes, and what stands for them in HTTP/2 (grpc/doc/PROTOCOL-HTTP2.md,
//! grpc/doc/http-grpc-status-mapping.md).

const std = @import("std");
const ErrorCode = @import("http2").ErrorCode;

pub const Code = enum(u8) {
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,

    /// A `grpc-status` that is no known number is `unknown`.
    pub fn parse(s: []const u8) Code {
        if (s.len == 0 or s.len > 2) return .unknown;
        var n: u8 = 0;
        for (s) |c| {
            if (!std.ascii.isDigit(c)) return .unknown;
            n = n * 10 + (c - '0');
        }
        return if (n <= 16) @enumFromInt(n) else .unknown;
    }

    /// For an answer that is not gRPC.
    pub fn fromHttp(status: u16) Code {
        return switch (status) {
            400 => .internal,
            401 => .unauthenticated,
            403 => .permission_denied,
            404 => .unimplemented,
            429, 502, 503, 504 => .unavailable,
            else => .unknown,
        };
    }

    pub fn fromReset(code: ErrorCode) Code {
        return switch (code) {
            .refused_stream => .unavailable,
            .cancel => .cancelled,
            .enhance_your_calm => .resource_exhausted,
            .inadequate_security => .permission_denied,
            else => .internal,
        };
    }
};

pub const Status = struct {
    code: Code = .ok,
    /// For people. From a peer it is given as it came: it may hold controls or bytes that are not UTF-8.
    message: []const u8 = "",
};

/// `grpc-message`: everything but printable ASCII, and "%", percent-encoded.
pub fn encodeMessage(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var n: usize = 0;
    for (0..s.len) |i| n += if (asIs(s, i)) 1 else 3;
    const out = try arena.alloc(u8, n);
    var at: usize = 0;
    for (s, 0..) |c, i| {
        if (asIs(s, i)) {
            out[at] = c;
            at += 1;
        } else {
            out[at..][0..3].* = percent(c);
            at += 3;
        }
    }
    return out;
}

/// A field value cannot begin or end with a blank.
fn asIs(s: []const u8, i: usize) bool {
    return plain(s[i]) and (s[i] != ' ' or (i > 0 and i + 1 < s.len));
}

fn percent(c: u8) [3]u8 {
    const digits = "0123456789ABCDEF";
    return .{ '%', digits[c >> 4], digits[c & 15] };
}

fn plain(c: u8) bool {
    return c >= 0x20 and c <= 0x7e and c != '%';
}

/// What is not a proper escape stays as it is: a broken message must not hide the status.
pub fn decodeMessage(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            const high = std.fmt.charToDigit(s[i + 1], 16) catch 16;
            const low = std.fmt.charToDigit(s[i + 2], 16) catch 16;
            if (high < 16 and low < 16) {
                out[n] = high << 4 | low;
                i += 3;
                continue;
            }
        }
        out[n] = s[i];
        i += 1;
    }
    return out[0..n];
}

test encodeMessage {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The message of the interop test special_status_message.
    const special = "\t\ntest with whitespace\r\nand Unicode BMP \u{263a} and non-BMP \u{1f608}\t\n";
    const sent = try encodeMessage(arena, special);
    try std.testing.expectEqualStrings("%09%0Atest with whitespace%0D%0Aand Unicode BMP %E2%98%BA and non-BMP %F0%9F%98%88%09%0A", sent);
    try std.testing.expectEqualStrings(special, try decodeMessage(arena, sent));
    for ([_][]const u8{ "", " ", "  a  ", "100%", "%zz%4", "%41%", "a%" }) |s| {
        const e = try encodeMessage(arena, s);
        try std.testing.expectEqualStrings(s, try decodeMessage(arena, e));
        if (e.len > 0) try std.testing.expect(e[0] != ' ' and e[e.len - 1] != ' ');
    }
    try std.testing.expectEqualStrings("A%zz%4", try decodeMessage(arena, "%41%zz%4"));
}

test "Code.parse" {
    try std.testing.expectEqual(.ok, Code.parse("0"));
    try std.testing.expectEqual(.unauthenticated, Code.parse("16"));
    for ([_][]const u8{ "", "17", "-1", "x", "999999999999", "1 " }) |s| try std.testing.expectEqual(.unknown, Code.parse(s));
}
