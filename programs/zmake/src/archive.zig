//! `library(member)`: names and times of the members of an `ar` archive.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const files = @import("files.zig");
const dirs = @import("dirs.zig");
const sysm = @import("sys.zig");
const Make = make.Make;
const Error = make.Error;

pub const Split = struct { archive: []const u8, member: []const u8 };

/// null when the name is not of a member.
pub fn split(name: []const u8) ?Split {
    if (name.len < 4 or name[name.len - 1] != ')') return null;
    const i = std.mem.indexOfScalar(u8, name, '(') orelse return null;
    if (i == 0 or i + 2 == name.len) return null;
    if (name[i + 1] == '(' and name[name.len - 2] == ')')
        return .{ .archive = name[0..i], .member = name[i + 2 .. name.len - 2] };
    return .{ .archive = name[0..i], .member = name[i + 1 .. name.len - 1] };
}

const magic = "!<arch>\n";

pub const Member = struct { name: []const u8, date: i64 };

/// Steps through the headers. The text comes from any file, so every number is checked.
pub const Iterator = struct {
    m: *Make,
    fd: sysm.Fd,
    a: std.mem.Allocator,
    /// The table of long names, `//`.
    names: []const u8 = "",
    skip: u64 = 0,

    fn exactly(it: *Iterator, buf: []u8) bool {
        var n: usize = 0;
        while (n < buf.len) {
            const got = it.m.sys.read(it.fd, buf[n..]) catch |e| {
                if (e == error.Intr and sysm.pendingSignal() == 0) continue;
                return false;
            };
            if (got == 0) return false;
            n += got;
        }
        return true;
    }
    fn pass(it: *Iterator, count: u64) bool {
        var left = count;
        var buf: [16384]u8 = undefined;
        while (left > 0) {
            const n: usize = @intCast(@min(left, buf.len));
            if (!it.exactly(buf[0..n])) return false;
            left -= n;
        }
        return true;
    }

    pub fn next(it: *Iterator) Error!?Member {
        while (true) {
            if (!it.pass(it.skip)) return null;
            var h: [60]u8 = undefined;
            if (!it.exactly(&h) or h[58] != '`' or h[59] != '\n') return null;
            const size = std.fmt.parseInt(u40, text.trim(h[48..58]), 10) catch return null;
            const date = std.fmt.parseInt(i64, text.trim(h[16..28]), 10) catch 0;
            it.skip = size + size % 2;
            const field = text.trimRight(h[0..16]);
            if (text.eql(field, "//")) {
                if (size > 1 << 24) return null;
                const t = try it.a.alloc(u8, @intCast(size));
                if (!it.exactly(t)) return null;
                it.names = t;
                it.skip = size % 2;
                continue;
            }
            if (text.eql(field, "/") or text.eql(field, "/SYM64/") or std.mem.startsWith(u8, field, "__.SYMDEF")) continue;
            if (std.mem.startsWith(u8, field, "#1/")) {
                // BSD: the name stands before the data.
                const n = std.fmt.parseInt(u32, field[3..], 10) catch return null;
                if (n > size or n > 4096) return null;
                const t = try it.a.alloc(u8, n);
                if (!it.exactly(t)) return null;
                it.skip -= n;
                const name = std.mem.sliceTo(t, 0);
                if (std.mem.startsWith(u8, name, "__.SYMDEF")) continue;
                return .{ .name = name, .date = date };
            }
            if (field.len > 1 and field[0] == '/') {
                const at = std.fmt.parseInt(usize, field[1..], 10) catch return null;
                if (at >= it.names.len) return null;
                const s = std.mem.sliceTo(it.names[at..], '\n');
                return .{ .name = if (s.len > 0 and s[s.len - 1] == '/') s[0 .. s.len - 1] else s, .date = date };
            }
            const s = if (field.len > 1 and field[field.len - 1] == '/') field[0 .. field.len - 1] else field;
            return .{ .name = try it.a.dupe(u8, s), .date = date };
        }
    }
};

pub fn open(m: *Make, a: std.mem.Allocator, name: []const u8) Error!?Iterator {
    const p = try m.path(name);
    defer m.gpa.free(p);
    const fd = m.sys.open(p, .{}, 0) catch return null;
    var it: Iterator = .{ .m = m, .fd = fd, .a = a };
    var head: [8]u8 = undefined;
    if (!it.exactly(&head) or !text.eql(&head, magic)) {
        m.sys.close(fd);
        return null;
    }
    return it;
}

/// The time of the member, in nanoseconds; missing when there is none.
pub fn memberTime(m: *Make, archive: []const u8, member: []const u8) Error!i64 {
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    var it = try open(m, tmp.allocator(), archive) orelse return files.Time.missing;
    defer m.sys.close(it.fd);
    const want = text.filePart(member);
    while (try it.next()) |x| if (text.eql(x.name, want)) {
        return std.math.clamp(x.date, 0, 1 << 33) * 1_000_000_000;
    };
    return files.Time.missing;
}

pub fn globMembers(m: *Make, a: std.mem.Allocator, archive: []const u8, pattern: []const u8, out: *std.ArrayList([]const u8)) Error!void {
    var it = try open(m, a, archive) orelse return;
    defer m.sys.close(it.fd);
    const start = out.items.len;
    while (try it.next()) |x| if (dirs.matches(pattern, x.name)) {
        try out.append(a, try std.mem.concat(a, u8, &.{ archive, "(", x.name, ")" }));
    };
    std.mem.sort([]const u8, out.items[start..], {}, text.lessThan);
}

test split {
    const x = split("lib.a(m.o)").?;
    try std.testing.expectEqualStrings("lib.a", x.archive);
    try std.testing.expectEqualStrings("m.o", x.member);
    try std.testing.expectEqual(null, split("foo(bar).baz"));
    try std.testing.expectEqual(null, split("(%)"));
    try std.testing.expectEqualStrings("sym", split("l((sym))").?.member);
}
