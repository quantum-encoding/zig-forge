//! Tag lists: `name=value; name=value`, RFC 6376 section 3.2. DKIM, ARC and DMARC write their
//! fields and records this way.

const std = @import("std");
const text = @import("text.zig");

pub const Error = error{BadTags};

pub const List = struct {
    items: [max]Tag = undefined,
    len: usize = 0,

    pub const max = 40;
    pub const Tag = struct { name: []const u8, value: []const u8 };

    /// Slices of `s`. White space around names and values goes; folds inside values stay, see
    /// `strip`. A name may come once.
    pub fn parse(s: []const u8) Error!List {
        var l: List = .{};
        var it = std.mem.splitScalar(u8, s, ';');
        while (it.next()) |part| {
            const p = text.trim(part);
            if (p.len == 0) {
                // Only the last semicolon may have nothing behind it.
                if (it.peek() != null) return error.BadTags;
                break;
            }
            const eq = std.mem.indexOfScalar(u8, p, '=') orelse return error.BadTags;
            const name = text.trim(p[0..eq]);
            if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return error.BadTags;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.BadTags;
            const value = text.trim(p[eq + 1 ..]);
            for (value) |c| if (text.isControl(c) and c != '\r' and c != '\n') return error.BadTags;
            if (l.get(name) != null or l.len == max) return error.BadTags;
            l.items[l.len] = .{ .name = name, .value = value };
            l.len += 1;
        }
        return l;
    }

    pub fn get(l: *const List, name: []const u8) ?[]const u8 {
        for (l.items[0..l.len]) |t| if (std.mem.eql(u8, t.name, name)) return t.value;
        return null;
    }
};

/// The value without any white space.
pub fn strip(a: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: text.List = try .initCapacity(a, s.len);
    for (s) |c| switch (c) {
        ' ', '\t', '\r', '\n' => {},
        else => try out.append(a, c),
    };
    return out.items;
}

/// Base64 with white space anywhere, otherwise strict.
pub fn base64(a: std.mem.Allocator, s: []const u8) (std.mem.Allocator.Error || Error)![]const u8 {
    const clean = try strip(a, s);
    const d = std.base64.standard.Decoder;
    const out = try a.alloc(u8, d.calcSizeForSlice(clean) catch return error.BadTags);
    d.decode(out, clean) catch return error.BadTags;
    return out;
}

/// Unsigned decimal, digits only.
pub fn number(s: []const u8) Error!u64 {
    if (s.len == 0 or s.len > 19) return error.BadTags;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.BadTags;
    return std.fmt.parseInt(u64, s, 10) catch error.BadTags;
}

/// Whether `item` is in a list separated by colons, without regard to case.
pub fn listHas(s: []const u8, item: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |x| if (std.ascii.eqlIgnoreCase(text.trim(x), item)) return true;
    return false;
}

test "tag lists" {
    const t = std.testing;
    const l = try List.parse(" v=1; a = b c ;\r\n x=; b=a==;");
    try t.expectEqual(4, l.len);
    try t.expectEqualStrings("b c", l.get("a").?);
    try t.expectEqualStrings("", l.get("x").?);
    try t.expectEqualStrings("a==", l.get("b").?);
    try t.expectEqual(0, (try List.parse("")).len);
    for ([_][]const u8{ "a", "a=1;;b=2", "a=1;a=2", "=1", "1a=2", "a b=1", "a=\x00", ";" }) |bad| try t.expectError(error.BadTags, List.parse(bad));
    try t.expect(listHas("a : B", "b") and !listHas("ab", "a"));
    for ([_][]const u8{ "", "-1", "+1", "1_0", "99999999999999999999", "00000000000000000001" }) |bad| try t.expectError(error.BadTags, number(bad));

    var many: [List.max + 1][5]u8 = undefined;
    for (&many, 0..) |*x, i| x.* = .{ 'a', '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)), '=', ';' };
    const all = std.mem.sliceAsBytes(&many);
    try t.expectEqual(List.max, (try List.parse(all[0 .. List.max * 5])).len);
    try t.expectError(error.BadTags, List.parse(all));
}
