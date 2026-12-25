//! Charsets to UTF-8: UTF-8 itself, US-ASCII, and the single-byte ones. The multi-byte Asian
//! charsets are not here; `find` returns null for them.

const std = @import("std");
const text = @import("text.zig");
const tables = @import("charset_tables.zig");

pub const Charset = union(enum) {
    /// Also stands for US-ASCII: undeclared eight-bit text is nearly always UTF-8.
    utf8,
    latin1,
    table: *const [128]u16,

    pub fn eql(x: Charset, y: Charset) bool {
        return switch (x) {
            .table => |t| y == .table and y.table == t,
            else => std.meta.activeTag(x) == std.meta.activeTag(y),
        };
    }
};

pub fn find(name: []const u8) ?Charset {
    const eq = std.ascii.eqlIgnoreCase;
    for ([_][]const u8{ "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968" }) |n| if (eq(name, n)) return .utf8;
    for ([_][]const u8{ "iso-8859-1", "latin1", "iso8859-1", "iso_8859-1" }) |n| if (eq(name, n)) return .latin1;
    // "cp1252" for "windows-1252", "iso8859-2" and "iso_8859-2" for "iso-8859-2", and the forms
    // with a direction (RFC 1556), which say nothing about the bytes.
    var buf: [16]u8 = undefined;
    const wanted = if (std.ascii.startsWithIgnoreCase(name, "cp") and name.len <= 6)
        std.fmt.bufPrint(&buf, "windows-{s}", .{name[2..]}) catch return null
    else if (std.ascii.startsWithIgnoreCase(name, "iso8859-") and name.len <= 10)
        std.fmt.bufPrint(&buf, "iso-{s}", .{name[3..]}) catch return null
    else if (std.ascii.startsWithIgnoreCase(name, "iso_8859-") and name.len <= 11)
        std.fmt.bufPrint(&buf, "iso-{s}", .{name[4..]}) catch return null
    else if (eq(name, "iso-8859-8-i") or eq(name, "iso-8859-8-e") or eq(name, "iso-8859-6-i") or eq(name, "iso-8859-6-e"))
        name[0..10]
    else
        name;
    for (&tables.tables) |*t| if (eq(wanted, t.name)) return .{ .table = &t.high };
    return null;
}

pub fn append(a: std.mem.Allocator, out: *text.List, charset: Charset, bytes: []const u8, controls: text.Controls) std.mem.Allocator.Error!void {
    switch (charset) {
        .utf8 => try text.appendUtf8(a, out, bytes, controls),
        .latin1 => for (bytes) |b| try text.appendCodepoint(a, out, b, controls),
        .table => |t| for (bytes) |b| try text.appendCodepoint(a, out, if (b < 0x80) b else t[b - 0x80], controls),
    }
}

test "names" {
    const t = std.testing;
    try t.expect(find("UTF-8").? == .utf8);
    try t.expect(find("CP1252").?.eql(find("windows-1252").?));
    try t.expect(find("ISO8859-15").?.eql(find("iso_8859-15").?));
    try t.expect(find("iso-8859-8-I").?.eql(find("iso-8859-8").?));
    try t.expect(find("iso-8859-1").? == .latin1);
    for ([_][]const u8{ "", "cp", "gb2312", "iso-2022-jp", "iso8859-", "windows-9999" }) |n| try t.expect(find(n) == null);
}
