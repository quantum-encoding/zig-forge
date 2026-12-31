const std = @import("std");
const f = @import("zfiles_ui");
const names = f.names;
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;

test "names: what does not show is spelled out, and no two names look the same" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "notes.txt", "notes.txt" },
        .{ "caf\u{e9} \u{65e5}\u{672c} \u{1f600}", "caf\u{e9} \u{65e5}\u{672c} \u{1f600}" },
        .{ "a\\b", "a\\b" },
        .{ "a\\x0Ab", "a\\\\x0Ab" },
        .{ "a\\b\n", "a\\\\b\\x0A" },
        .{ "\x1b[2J\x1b]0;x\x07", "\\x1B[2J\\x1B]0;x\\x07" },
        // The extension that is not one: "gpj.exe" behind a right-to-left override.
        .{ "photo\u{202e}gpj.exe", "photo\\u{202E}gpj.exe" },
        .{ "a\u{200b}b", "a\\u{200B}b" },
        .{ "\xff\xc3", "\\xFF\\xC3" },
        .{ "\u{9b}1m", "\\u{9B}1m" },
        .{ "\x7f", "\\x7F" },
    }) |c| {
        var b: [names.max_shown]u8 = undefined;
        try eq(c[1], names.safe(&b, c[0]));
    }
    // Any bytes: UTF-8, nothing hidden, and told apart.
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..20_000) |i| {
        var n: [names.max]u8 = undefined;
        const name = n[0 .. 1 + r.uintLessThan(usize, if (i % 50 == 0) names.max else 4)];
        r.bytes(name);
        if (i % 2 == 0) for (name) |*c| {
            c.* = "\\x1B{}u\x1b\xe2\x80\xaea"[c.* % 12];
        };
        var b: [names.max_shown]u8 = undefined;
        const s = names.safe(&b, name);
        var it = (try std.unicode.Utf8View.init(s)).iterator();
        while (it.nextCodepoint()) |cp| try expect(cp >= 0x20 and !(cp >= 0x7f and cp < 0xa0) and !(cp >= 0x2028 and cp <= 0x202e));
        const got = try seen.getOrPut(a, try a.dupe(u8, s));
        if (std.mem.indexOfScalar(u8, name, 0) == null) {
            var back: [names.max]u8 = undefined;
            try eq(name, names.unsafe(&back, s).?);
        }
        if (got.found_existing) try eq(got.value_ptr.*, name) else got.value_ptr.* = try a.dupe(u8, name);
    }
}

test "names: one that is typed spells what does not show; what spells nothing is no name" {
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "", "" },
        .{ "a\\b", "a\\b" },
        .{ "a\\\\b", "a\\b" },
        .{ "a\\x0Ab", "a\nb" },
        .{ "a\\x0ab\\u{202E}", "a\nb\u{202e}" },
        .{ "a\\\\x0A", "a\\x0A" },
        .{ "\\x00", null },
        .{ "\\u{0}", null },
        .{ "\\x1", null },
        .{ "\\xZZ", null },
        .{ "\\u{}", null },
        .{ "\\u{D800}", null },
        .{ "\\u{110000}", null },
        .{ "\\u202E", null },
        .{ "\\x41\\n", null },
        .{ "\\x41\\", null },
    }) |c| {
        var b: [16]u8 = undefined;
        const got = names.unsafe(&b, c[0]);
        if (c[1]) |want| try eq(want, got.?) else try expect(got == null);
    }
    var short: [3]u8 = undefined;
    for ([_][]const u8{ "abcd", "\\x41bcd", "ab\\u{20AC}" }) |t| try expect(names.unsafe(&short, t) == null);
}

test "names: a new one is refused if it cannot be, or would not show" {
    const long: [256]u8 = @splat('x');
    for ([_][]const u8{ "a", "a b", "...", ".x", "\u{e9}", "a\\b", long[0..255] }) |n| try expect(names.wrong(n) == null);
    const Case = struct { []const u8, names.Bad };
    for ([_]Case{ .{ "", .empty }, .{ ".", .dots }, .{ "..", .dots }, .{ "a/b", .slash }, .{ &long, .too_long }, .{ "a\nb", .hidden }, .{ "a\u{202e}b", .hidden }, .{ "\xff", .hidden } }) |c| {
        try testing.expectEqual(c[1], names.wrong(c[0]).?);
        try expect(names.why(c[1]).len > 0);
    }
}

test "names: another for one that is taken; paths" {
    const Case = struct { []const u8, usize, []const u8 };
    for ([_]Case{
        .{ "photo.jpg", 2, "photo (2).jpg" },
        .{ "README", 3, "README (3)" },
        .{ ".profile", 2, ".profile (2)" },
        .{ "a.tar.gz", 12, "a.tar (12).gz" },
        .{ "v1.this-is-no-extension", 2, "v1.this-is-no-extension (2)" },
    }) |c| {
        var b: [names.max]u8 = undefined;
        try eq(c[2], names.numbered(&b, c[0], c[1]));
    }
    // One of the full length, of characters of two bytes, is cut between two of them.
    var long: [255]u8 = undefined;
    for (0..125) |i| long[2 * i ..][0..2].* = "\u{e9}".*;
    long[250..255].* = ".text".*;
    var b: [names.max]u8 = undefined;
    const got = names.numbered(&b, &long, 22);
    try expect(got.len <= 255 and std.unicode.utf8ValidateSlice(got) and std.mem.endsWith(u8, got, " (22).text"));

    try eq("c", names.base("/a/b/c/"));
    try eq("/", names.base("/"));
    try eq("/a/b", names.parent("/a/b/c"));
    try eq("/", names.parent("/a"));
    try eq("/", names.parent("/"));
    try expect(names.within("/a/b", "/a") and names.within("/a", "/a") and names.within("/a", "/") and !names.within("/ab", "/a") and !names.within("/", "/a"));
}

test "trash: records as the specification's own example, and as other programs write them" {
    var b: [f.trash.max_record]u8 = undefined;
    // The FreeDesktop.org Trash specification 1.0, "The $trash/info directory".
    const example = "[Trash Info]\nPath=foo/bar/meow.bow-wow\nDeletionDate=2004-08-31T22:32:08\n";
    try eq(example, try f.trash.record(&b, "foo/bar/meow.bow-wow", "2004-08-31T22:32:08"));
    var p: [f.trash.max_path]u8 = undefined;
    // A relative path is for the trash of another disk, which this is not.
    try expect(f.trash.origin(&p, example) == null);
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        // GLib (gio trash) and KDE escape so.
        .{ "[Trash Info]\nPath=/home/u/a%20b/caf%C3%A9%25.txt\nDeletionDate=2026-12-25T10:00:00\n", "/home/u/a b/caf\u{e9}%.txt" },
        .{ "[Trash Info]\nDeletionDate=2026-12-25T10:00:00\nX-Other=1\nPath=/a\nPath=/b\n", "/a" },
        .{ "[Trash Info]\r\nPath=/a\r\n", "/a" },
        .{ "Path=/a\n", null },
        .{ "[Trash Info]\n[Other]\nPath=/a\n", null },
        .{ "[Trash Info]\nPath=/a%2\n", null },
        .{ "[Trash Info]\nPath=/a%zz\n", null },
        .{ "[Trash Info]\nPath=/a%00b\n", null },
        .{ "[Trash Info]\nPath=/a/../../etc/passwd\n", null },
        .{ "[Trash Info]\nPath=/a/%2e%2e/b\n", null },
        .{ "[Trash Info]\nPath=/\n", null },
        .{ "[Trash Info]\nPath=\n", null },
        .{ "", null },
    }) |c| {
        const got = f.trash.origin(&p, c[0]);
        if (c[1]) |want| try eq(want, got.?) else try expect(got == null);
    }
    // What is escaped is what Python's urllib.parse.quote escapes, given RFC 2396's marks as safe.
    for ([_][2][]const u8{
        .{ "/home/u/!\x22#$%&'()*+,-.0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\x5c]^_`abcdefghijklmnopqrstuvwxyz{|}~", "/home/u/!%22%23%24%25%26'()*%2B%2C-.0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~" },
        .{ "/tmp/tab\x09 nl\x0a \x7f caf\xc3\xa9 \xe6\x97\xa5", "/tmp/tab%09%20nl%0A%20%7F%20caf%C3%A9%20%E6%97%A5" },
    }) |c| {
        const text = try f.trash.record(&b, c[0], "x");
        const line = text["[Trash Info]\nPath=".len..];
        try eq(c[1], line[0..std.mem.indexOfScalar(u8, line, '\n').?]);
    }
    // Every byte a name can have comes back.
    var all: [255]u8 = undefined;
    all[0] = '/';
    for (all[1..], 2..) |*c, i| c.* = if (i == '/') 'x' else @intCast(i);
    try eq(&all, f.trash.origin(&p, try f.trash.record(&b, &all, "2026-01-01T00:00:00")).?);
}
