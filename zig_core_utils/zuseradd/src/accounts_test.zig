//! Tests of accounts.zig. Days are from `date -u -d DATE +%s` of GNU coreutils; how numbers
//! are chosen is compared with shadow-utils in ../test/anchors.py.

const std = @import("std");
const accounts = @import("accounts.zig");
const Table = accounts.Table;
const t = std.testing;

const text = "root:x:0:0:root:/root:/bin/sh\n# note\n\nalice:x:1000:1000:A:/home/alice:/bin/sh\n+nis::::::\nbroken\nbob:x:1001:1001::/home/bob:";

fn arena() std.heap.ArenaAllocator {
    return .init(t.allocator);
}

test "lines that are not touched stay" {
    var a = arena();
    defer a.deinit();
    var x = try Table.parse(a.allocator(), text, 7);
    try t.expectEqualStrings(text ++ "\n", try x.text());
    const i = (try x.find("alice")).?;
    try x.set(i, accounts.passwd.comment, "B");
    try x.add(&.{ "c", "x", "5", "5", "", "/", "" });
    try t.expectEqualStrings("root:x:0:0:root:/root:/bin/sh\n# note\n\nalice:x:1000:1000:B:/home/alice:/bin/sh\n+nis::::::\nbroken\nbob:x:1001:1001::/home/bob:\nc:x:5:5::/:\n", try x.text());
    try t.expect(x.changed);
    try t.expectEqual(null, try x.find("+nis"));
    try t.expectEqual(null, try x.find("broken"));
    try t.expectEqual(null, try x.find(""));
    var empty = try Table.parse(a.allocator(), "", 7);
    try t.expectEqualStrings("", try empty.text());
}

test "nothing breaks out of its field" {
    var a = arena();
    defer a.deinit();
    var x = try Table.parse(a.allocator(), text, 7);
    for ([_][]const u8{ "a:b", "a\nroot2:x:0:0::/:/bin/sh", "\r", "\x00", "\x7f", "\x1b[2J" }) |s| {
        try t.expectError(error.BadText, x.set(0, 4, s));
        try t.expectError(error.BadText, x.add(&.{ "c", "x", "5", "5", s, "/", "" }));
    }
    try t.expect(!x.changed);
}

test "damaged files" {
    var a = arena();
    defer a.deinit();
    const x = try Table.parse(a.allocator(), "a:x:1:1:::\na:x:0:0:::\nb:x:1\nc:x:1:1:::::\n", 7);
    try t.expectError(error.Duplicate, x.find("a"));
    try t.expectError(error.Malformed, x.find("b"));
    try t.expectError(error.Malformed, x.find("c"));
}

test "members" {
    var a = arena();
    defer a.deinit();
    var x = try Table.parse(a.allocator(), "w:x:1:al,alice,bob\ne:x:2:\nshort:x\n", 4);
    try t.expect(x.hasMember(0, 3, "al") and !x.hasMember(0, 3, "ali") and !x.hasMember(1, 3, "al"));
    try x.addMember(0, 3, "bob");
    try t.expect(!x.changed);
    try x.addMember(1, 3, "bob");
    try x.changeMemberAll(3, "bob", "rob");
    try x.changeMemberAll(3, "al", null);
    try t.expectEqualStrings("w:x:1:alice,rob\ne:x:2:rob\nshort:x\n", try x.text());
}

test "numbers that are free" {
    var a = arena();
    defer a.deinit();
    const x = try Table.parse(a.allocator(), "a:x:1000:\nb:x:1005:\nc:x:70000:\nd:x:999:\ne:x:990:\nf:x:-1:\ng:x:4294967295:\n", 4);
    try t.expectEqual(1006, x.freeId(2, 1000, 60000, false).?);
    try t.expectEqual(989, x.freeId(2, 500, 999, true).?);
    try t.expectEqual(998, x.freeId(2, 990, 999, true).?);
    try t.expectEqual(1001, x.freeId(2, 1000, 1005, false).?);
    try t.expectEqual(2000, x.freeId(2, 2000, 3000, false).?);
    try t.expectEqual(3000, x.freeId(2, 2000, 3000, true).?);
    try t.expectEqual(null, x.freeId(2, 1000, 1000, false));
    try t.expectEqual(null, x.freeId(2, 5, 4, false));
    try t.expectEqual(4294967294, x.freeId(2, accounts.max_id, accounts.max_id, false).?);
    try t.expectEqual(null, accounts.number("4294967295"));
    try t.expectEqual(null, accounts.number("+5"));
    try t.expectEqual(null, accounts.number(""));
}

test "names and paths" {
    for ([_][]const u8{ "a", "Alice", "_x", "a.b-c", "9ab", "pc$", "abcdefghijklmnopqrstuvwxyz123456" }) |s| try t.expect(accounts.isName(s));
    for ([_][]const u8{ "", "-a", "1", "007", ".", "..", "a b", "a:b", "a/b", "$", "a$b", "é", "a\n", "abcdefghijklmnopqrstuvwxyz1234567" }) |s| try t.expect(!accounts.isName(s));
    for ([_][]const u8{ "/", "/home/a b", "/a..b" }) |s| try t.expect(accounts.isPath(s));
    for ([_][]const u8{ "", "home", "/a/../b", "/a:b", "/a\n" }) |s| try t.expect(!accounts.isPath(s));
}

test "names for new accounts" {
    for ([_][]const u8{ "a", "_x", "ann", "a-b_c9", "abcdefghijklmnopqrstuvwxyz123456" }) |s| try t.expect(accounts.isNewName(s) and accounts.isName(s));
    for ([_][]const u8{ "", ".ann.new", ".ann~new", "a.b", "Alice", "aB", "9ab", "-a", "pc$", "a~", "a b", "a/b", "a:b", "é", "a\n", "abcdefghijklmnopqrstuvwxyz1234567" }) |s| try t.expect(!accounts.isNewName(s));
}

test "the rule that names a user" {
    const rules = "# allow ann as root run any\n\nallow bob as root run any\n  allow :ops as\tcarl with input run /bin/x a\n" ++
        "allow bob as root run /bin/passwd dan\nallow eve\n";
    for ([_]struct { []const u8, ?usize }{
        .{ "ann", null }, .{ "bob", 3 }, .{ "ops", 4 }, .{ "carl", 4 }, .{ "a", 4 }, .{ "dan", 5 }, .{ "eve", 6 }, .{ "bo", null }, .{ "bobby", null },
        // The words of the form itself, and the program.
        .{ "allow", null }, .{ "as", null }, .{ "with", null }, .{ "input", null }, .{ "run", null }, .{ "any", null }, .{ "/bin/passwd", null },
    }) |c| try t.expectEqual(c[1], accounts.ruleFor(rules, c[0]));
    try t.expectEqual(1, accounts.ruleFor("allow bob as root run any", "bob"));
    try t.expectEqual(1, accounts.ruleFor("allow bob as root run any\r\n", "root"));
    try t.expectEqual(null, accounts.ruleFor("", "bob"));
}

test "dates" {
    var a = arena();
    defer a.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", "" },                     .{ "-1", "" },                .{ "0", "0" },
        .{ "1970-01-01", "0" },          .{ "2000-02-29", "11016" },   .{ "2030-01-02", "21916" },
        .{ "2100-03-01", "47541" },      .{ "9999-12-31", "2932896" }, .{ "2100-02-29", null },
        .{ "2023-04-31", null },         .{ "2023-00-01", null },      .{ "2023-13-01", null },
        .{ "1969-12-31", null },         .{ "2023-1-01", null },       .{ "tomorrow", null },
        .{ "-5", null },                 .{ "2023-01-01 ", null },
    }) |c| {
        errdefer std.debug.print("for {s}\n", .{c[0]});
        try t.expectEqualDeep(c[1], try accounts.expiry(a.allocator(), c[0]));
    }
}

test "settings" {
    const defs = "# UID_MIN 5\nUID_MIN\t\t 1000\nUID_MINIMUM 7\nUMASK 022\nX=\"a b\"\nEMPTY\nHEX 0x1f\nUID_MIN 2000\r\nBAD -3";
    try t.expectEqual(2000, accounts.settingNumber(defs, "UID_MIN").?);
    try t.expectEqual(0o22, accounts.settingNumber(defs, "UMASK").?);
    try t.expectEqual(31, accounts.settingNumber(defs, "HEX").?);
    try t.expectEqualStrings("a b", accounts.setting(defs, "X").?);
    try t.expectEqual(null, accounts.setting(defs, "EMPTY"));
    try t.expectEqual(null, accounts.settingNumber(defs, "BAD"));
}

test "the journal is whole or nothing" {
    var a = arena();
    defer a.deinit();
    const allowed = [_][]const u8{ "passwd", "shadow" };
    const steps = [_]accounts.Journal.Step{ .{ .name = "shadow", .old = @splat(1), .new = @splat(2) }, .{ .name = "passwd", .old = @splat(3), .new = @splat(0xff) } };
    const s = try accounts.Journal.write(a.allocator(), &steps);
    const r = (try accounts.Journal.read(a.allocator(), s, &allowed)).?;
    try t.expectEqualDeep(@as([]const accounts.Journal.Step, &steps), r);
    for (0..s.len) |n| try t.expectEqual(null, try accounts.Journal.read(a.allocator(), s[0..n], &allowed));
    try t.expectEqual(null, try accounts.Journal.read(a.allocator(), s, allowed[0..1]));
}

test "fuzz" {
    const F = struct {
        fn one(_: void, s: *t.Smith) !void {
            var b: [300]u8 = undefined;
            try all(b[0..s.slice(&b)]);
        }
        fn all(x: []const u8) !void {
            var a = arena();
            defer a.deinit();
            const m = a.allocator();
            for ([_]usize{ 4, 7, 9 }) |n| {
                var y = try Table.parse(m, x, n);
                for (0..y.lines.items.len) |i| {
                    const name = y.get(i, 0);
                    const at = (y.find(name) catch continue) orelse continue;
                    const lines = y.lines.items.len;
                    try y.set(at, n - 1, "v");
                    // A list that already holds what may not be written is refused, not passed on.
                    y.addMember(at, 3, "m") catch |e| {
                        try t.expectEqual(error.BadText, e);
                        try t.expect(!accounts.isText(y.get(at, 3)));
                    };
                    try t.expectEqual(lines, y.lines.items.len);
                    try t.expectEqual(n - 1, std.mem.count(u8, y.lines.items[at], ":"));
                }
                _ = y.freeId(2, 0, 9, x.len % 2 == 0);
                _ = try Table.parse(m, try y.text(), n);
            }
            _ = accounts.settingNumber(x, "A");
            _ = try accounts.expiry(m, x);
            _ = try accounts.Journal.read(m, x, &.{"a"});
        }
    };
    try t.fuzz({}, F.one, .{ .corpus = &.{ text, "a 00 00\nend\n", "A 0x5" } });
    var prng: std.Random.DefaultPrng = .init(3);
    const alphabet = "ab:,\n0159+-#A= x";
    for (0..10000) |_| {
        var b: [60]u8 = undefined;
        for (&b) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        try F.all(&b);
    }
}
