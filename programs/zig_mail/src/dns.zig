//! What message authentication asks the DNS, through a resolver the caller gives.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Type = enum(u16) { a = 1, ptr = 12, mx = 15, txt = 16, aaaa = 28 };

pub const Record = union(Type) {
    a: [4]u8,
    /// Host names come without the dot at the end.
    ptr: []const u8,
    mx: struct { preference: u16, host: []const u8 },
    /// The record's strings put together, with nothing between them.
    txt: []const u8,
    aaaa: [16]u8,
};

pub const Answer = union(enum) {
    /// Of the type that was asked for, aliases followed. May be empty.
    records: []const Record,
    /// The name does not exist (NXDOMAIN).
    no_name,
};

pub const Error = error{ DnsFailed, OutOfMemory };

pub const Resolver = struct {
    ctx: ?*anyopaque = null,
    /// The answer may be allocated from `a`, an arena. `DnsFailed` is for everything that may
    /// go better later: a timeout, SERVFAIL, an answer that cannot be read.
    queryFn: *const fn (ctx: ?*anyopaque, a: Allocator, name: []const u8, kind: Type) Error!Answer,

    pub fn query(r: Resolver, a: Allocator, name: []const u8, kind: Type) Error!Answer {
        // What cannot be a name in the DNS is not asked for.
        if (!hasLabels(name, ' ')) return .no_name;
        return r.queryFn(r.ctx, a, name, kind);
    }
};

/// Labels of 1 to 63 bytes, 253 together. Nothing is said about the characters, but that they
/// are printable ASCII and no spaces.
pub fn isName(name: []const u8) bool {
    return hasLabels(name, '!');
}

/// SPF records can ask for names with spaces in them.
fn hasLabels(name: []const u8, lowest: u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| if (c < lowest or c >= 0x7f) return false;
    }
    return true;
}

/// Whether `name` is `domain` or below it.
pub fn isWithin(name: []const u8, domain: []const u8) bool {
    if (name.len < domain.len or domain.len == 0) return false;
    if (!std.ascii.eqlIgnoreCase(name[name.len - domain.len ..], domain)) return false;
    return name.len == domain.len or name[name.len - domain.len - 1] == '.';
}

test "names" {
    const t = std.testing;
    try t.expect(isWithin("a.b.c", "B.c") and isWithin("b.c", "b.c"));
    try t.expect(!isWithin("ab.c", "b.c") and !isWithin("c", "b.c") and !isWithin("a", ""));
    try t.expect(isName("_x.a-b.c") and !isName("a..b") and !isName("a.") and !isName("a b") and !isName("ab\x00"));
}
