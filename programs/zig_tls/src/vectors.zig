//! Test support: looks up vectors in testdata/rfc8448.txt.

const std = @import("std");
const text = @embedFile("rfc8448.txt");

/// The first vector of `section` whose context contains `context` and whose label is `label`.
pub fn get(gpa: std.mem.Allocator, section: []const u8, context: []const u8, label: []const u8) ![]u8 {
    return nth(gpa, section, context, label, 0);
}

pub fn nth(gpa: std.mem.Allocator, section: []const u8, context: []const u8, label: []const u8, skip: usize) ![]u8 {
    var left = skip;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.splitScalar(u8, line, '|');
        const s = f.next().?;
        const c = f.next().?;
        const l = f.next().?;
        const hex = f.next().?;
        if (!std.mem.eql(u8, s, section) or !std.mem.eql(u8, l, label)) continue;
        if (std.mem.indexOf(u8, c, context) == null) continue;
        if (left != 0) {
            left -= 1;
            continue;
        }
        const out = try gpa.alloc(u8, hex.len / 2);
        errdefer gpa.free(out);
        return try std.fmt.hexToBytes(out, hex);
    }
    std.debug.print("no vector {s} / {s} / {s}\n", .{ section, context, label });
    return error.NoSuchVector;
}
