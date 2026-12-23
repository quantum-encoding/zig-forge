//! `data:` addresses (RFC 2397, as browsers read them), used only for pictures: the bytes are
//! in the page itself, so nothing is fetched. They are refused as places to go.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bytes = 16 << 20;

pub fn is(s: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, s, " \t\r\n"), "data:");
}

/// The bytes a `data:` address holds. Null when it is not one, is damaged or too large.
pub fn read(gpa: Allocator, s_in: []const u8) Allocator.Error!?[]u8 {
    const s = std.mem.trim(u8, s_in, " \t\r\n");
    if (!is(s) or s.len > max_bytes * 3) return null;
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    const head = std.mem.trimEnd(u8, s["data:".len..comma], " ");
    const encoded = std.ascii.endsWithIgnoreCase(head, "base64") and std.mem.indexOfScalar(u8, head, ';') != null;
    // A fragment is not part of the data.
    const body = s[comma + 1 .. if (std.mem.indexOfScalarPos(u8, s, comma, '#')) |h| (if (encoded) h else s.len) else s.len];
    var out = try std.ArrayList(u8).initCapacity(gpa, body.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        const high = if (c == '%' and i + 2 < body.len) std.fmt.charToDigit(body[i + 1], 16) catch null else null;
        const low = if (high != null) std.fmt.charToDigit(body[i + 2], 16) catch null else null;
        if (low) |l| {
            try out.append(gpa, high.? * 16 + l);
            i += 2;
        } else if (!(encoded and (c == ' ' or c == '\t' or c == '\r' or c == '\n'))) try out.append(gpa, c);
    }
    if (!encoded) return try out.toOwnedSlice(gpa);
    defer out.deinit(gpa);
    const text = std.mem.trimEnd(u8, out.items, "=");
    const d = std.base64.standard_no_pad.Decoder;
    const n = d.calcSizeForSlice(text) catch return null;
    if (n > max_bytes) return null;
    const bytes = try gpa.alloc(u8, n);
    d.decode(bytes, text) catch {
        gpa.free(bytes);
        return null;
    };
    return bytes;
}

test "data addresses" {
    const t = std.testing;
    const cases = .{
        .{ "data:,Hello%2C%20World!", "Hello, World!" },
        .{ "data:text/plain;base64,SGVsbG8sIFdvcmxkIQ==", "Hello, World!" },
        .{ " DATA:image/svg+xml;charset=utf-8;base64,SGVs\n bG8", "Hello" },
        .{ "data:image/svg+xml;utf8,<svg fill='%23fff'/>", "<svg fill='#fff'/>" },
        .{ "data:image/svg+xml,100%", "100%" },
        .{ "data:,%41%4", "A%4" },
        .{ "data:,%4", "%4" },
    };
    inline for (cases) |c| {
        const b = (try read(t.allocator, c[0])).?;
        defer t.allocator.free(b);
        try t.expectEqualStrings(c[1], b);
    }
    for ([_][]const u8{ "data:nothing", "http://a/,b", "data:;base64,***" }) |s| try t.expect(try read(t.allocator, s) == null);
}
