//! What a subject may be: tokens with dots between them.

const std = @import("std");
const protocol = @import("protocol.zig");

/// Tokens are followed by recursion.
pub const max_tokens = 4096;

/// For subscriptions and streams: `*` may be any token, `>` the last.
pub fn validPattern(s: []const u8) bool {
    if (!protocol.validField(s)) return false;
    var it = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (it.next()) |token| {
        n += 1;
        if (token.len == 0 or n > max_tokens) return false;
        if (std.mem.eql(u8, token, ">") and it.peek() != null) return false;
    }
    return true;
}

/// For publishing: no wildcards.
pub fn validLiteral(s: []const u8) bool {
    if (!validPattern(s)) return false;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |token| if (std.mem.eql(u8, token, "*") or std.mem.eql(u8, token, ">")) return false;
    return true;
}

pub fn matches(pattern: []const u8, subject: []const u8) bool {
    var p = std.mem.splitScalar(u8, pattern, '.');
    var s = std.mem.splitScalar(u8, subject, '.');
    while (true) {
        const want = p.next() orelse return s.next() == null;
        const have = s.next() orelse return false;
        if (std.mem.eql(u8, want, ">")) return true;
        if (!std.mem.eql(u8, want, "*") and !std.mem.eql(u8, want, have)) return false;
    }
}

/// Whether some subject belongs to both.
pub fn overlap(a: []const u8, b: []const u8) bool {
    var x = std.mem.splitScalar(u8, a, '.');
    var y = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const p = x.next();
        const q = y.next();
        if (p == null or q == null) return p == null and q == null;
        if (std.mem.eql(u8, p.?, ">") or std.mem.eql(u8, q.?, ">")) return true;
        if (std.mem.eql(u8, p.?, "*") or std.mem.eql(u8, q.?, "*")) continue;
        if (!std.mem.eql(u8, p.?, q.?)) return false;
    }
}

test "subjects as nats-server takes and refuses them" {
    // Asked of nats-server 2.15.4 with SUB and PUB.
    for ([_][]const u8{ "foo.*", "foo.>", ">", "foo.b*", "a" }) |s| try std.testing.expect(validPattern(s));
    for ([_][]const u8{ "foo..bar", "foo.", ".", ".a", "foo.>.bar", "", "a b", "a\nb" }) |s| try std.testing.expect(!validPattern(s));
    for ([_][]const u8{ "foo.b*", "a", "a>.b" }) |s| try std.testing.expect(validLiteral(s));
    for ([_][]const u8{ "foo.*", "foo.>", "foo..bar", "foo.", ">" }) |s| try std.testing.expect(!validLiteral(s));
}

test "overlap" {
    for ([_][2][]const u8{ .{ "a.*", "*.b" }, .{ "a.>", "a.b.c" }, .{ "a", "a" }, .{ ">", "x.y" }, .{ "a.*.c", "a.b.>" } }) |p|
        try std.testing.expect(overlap(p[0], p[1]) and overlap(p[1], p[0]));
    for ([_][2][]const u8{ .{ "a.*", "b.*" }, .{ "a.>", "a" }, .{ "a.b", "a.b.c" }, .{ "*", "a.b" } }) |p|
        try std.testing.expect(!overlap(p[0], p[1]) and !overlap(p[1], p[0]));
}
