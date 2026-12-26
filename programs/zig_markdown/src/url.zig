//! Which addresses a page or a terminal may link to.

const std = @import("std");

pub const Kind = enum { link, image };

const link_schemes = [_][]const u8{ "http", "https", "mailto", "ftp", "tel", "sms", "xmpp", "irc", "ircs", "news", "geo", "magnet" };
const image_schemes = [_][]const u8{ "http", "https" };
const image_types = [_][]const u8{ "image/png", "image/gif", "image/jpeg", "image/webp" };

/// Whether the address has no scheme or a known one. Like a browser, this ignores control
/// characters and spaces in a scheme, so they do not hide one.
pub fn isSafe(address: []const u8, kind: Kind) bool {
    var b: [8]u8 = undefined;
    var n: usize = 0;
    const colon = for (address, 0..) |c, i| {
        switch (c) {
            0...' ', 0x7f => continue,
            '/', '?', '#', '\\' => return true,
            ':' => break i,
            else => {},
        }
        if (n < b.len) b[n] = std.ascii.toLower(c);
        n += 1;
    } else return true;
    if (n > b.len) return false;
    const scheme = b[0..n];
    for (if (kind == .link) &link_schemes else @as([]const []const u8, &image_schemes)) |s| {
        if (std.mem.eql(u8, s, scheme)) return true;
    }
    if (kind == .image and std.mem.eql(u8, scheme, "data")) for (image_types) |t| {
        const rest = address[colon + 1 ..];
        if (std.ascii.startsWithIgnoreCase(rest, t) and rest.len > t.len and (rest[t.len] == ';' or rest[t.len] == ',')) return true;
    };
    return false;
}

/// Where the host of an address is, with the '@' before it and the port, or what would be there. Like
/// a browser, this takes any number of slashes of either kind before it.
pub fn host(address: []const u8) struct { start: usize, end: usize } {
    var i = std.mem.indexOfAny(u8, address, ":/\\?#") orelse address.len;
    if (i < address.len and address[i] == ':') i += 1 else i = 0;
    while (i < address.len and (address[i] <= ' ' or address[i] == '/' or address[i] == '\\')) i += 1;
    const end = std.mem.indexOfAnyPos(u8, address, i, "/\\?#") orelse address.len;
    return .{ .start = if (std.mem.lastIndexOfScalar(u8, address[i..end], '@')) |at| i + at else i, .end = end };
}

/// Characters that stay as they are in an address; others are written as %XX.
pub fn isPlain(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.+!*(),%#@?=;:/$~&'", c) != null;
}

/// Writes an address with nothing but printable ASCII.
pub fn write(w: *std.Io.Writer, address: []const u8) std.Io.Writer.Error!void {
    for (address) |c| {
        if (isPlain(c)) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}

test "hosts" {
    // As `new URL(address, "https://base.example/").host` says, which leaves out '@' and usual ports.
    for ([_][2][]const u8{
        .{ "http://a.b/c", "a.b" },          .{ "http://x@a.b:80?c", "@a.b:80" }, .{ "http:/\\/\n/x@y@a.b\\@c", "@a.b" }, .{ "//a.b#@c", "a.b" },
        .{ "\\\\x:y@a.b", "@a.b" },          .{ "http:a@b.c", "@b.c" },         .{ "http://[::1]:80/", "[::1]:80" },    .{ "", "" },
        .{ "http:", "" },
    }) |x| {
        const h = host(x[0]);
        try std.testing.expectEqualStrings(x[1], x[0][h.start..h.end]);
    }
}

test "schemes" {
    const t = std.testing;
    for ([_][]const u8{
        "http://a.b", "HTTPS://a.b", "mailto:a@b.c", "/a:b",          "a/b:c",            "?a:b", "#a:b", "",
        "a.html",     "//a.b",       "tel:+1",       "./java:script", " \nht\ttps://a.b",
    }) |s| try t.expect(isSafe(s, .link));
    for ([_][]const u8{
        "javascript:alert(1)",     "JaVaScRiPt:alert(1)",        " javascript:alert(1)", "java\nscript:alert(1)",
        "\x01javascript:alert(1)", "vbscript:x",                 "file:///etc/passwd",   "data:text/html,<script>",
        "javascript\t:alert(1)",   ":x",                         "blob:x",               "view-source:x",
        "jav\u{e4}script:x",       "data:image/png;base64,AAAA",
    }) |s| try t.expect(!isSafe(s, .link));
    try t.expect(isSafe("data:image/png;base64,AAAA", .image));
    try t.expect(isSafe("DATA:image/GIF;base64,AAAA", .image));
    try t.expect(!isSafe("data:image/svg+xml;base64,AAAA", .image));
    try t.expect(!isSafe("data:image/pngx", .image));
    try t.expect(!isSafe("mailto:a@b.c", .image));
}
