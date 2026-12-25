const std = @import("std");
const zlog = @import("zlog");
const entry = zlog.entry;
const testing = std.testing;
const eqs = testing.expectEqualStrings;

const head: entry.Head = .{ .realtime = 1065910455_003_000_000, .monotonic = 1_500_000_000, .boot = @splat(0xab), .severity = .err, .facility = .auth, .source = .syslog };

fn sample(buf: *[entry.max_len]u8, message: []const u8) !entry.View {
    var b = entry.Builder.init(buf, head);
    b.addInt(.pid, 77);
    b.addInt(.uid, 1001);
    b.addMessage(message);
    b.add(.tag, "", "su");
    b.add(.claimed_pid, "", "1");
    b.add(.structured, "a@1 k", "v\"");
    b.add(.structured, "a@1 k", "w");
    return entry.View.decode(b.finish());
}

test "text: one line, whatever the message holds" {
    var buf: [entry.max_len]u8 = undefined;
    var out: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try zlog.render.short(&w, &try sample(&buf, "two\nlines\t\\n \x1b[2J \xff \xc2\x9b \u{202e}rtl \u{2028} ä€𝄞"));
    try eqs("2003-10-11T22:14:15.003000Z err ~su[77] uid=1001: two\\nlines\\t\\\\n \\x1b[2J \\xff \\u{9b} \\u{202e}rtl \\u{2028} ä€𝄞\n", w.buffered());
}

test "text: escaping is safe for any bytes" {
    var prng = std.Random.DefaultPrng.init(2);
    const rng = prng.random();
    var in: [40]u8 = undefined;
    var out: [40 * 10]u8 = undefined;
    for (0..100_000) |_| {
        const n = rng.uintAtMost(usize, in.len);
        for (in[0..n]) |*c| c.* = if (rng.boolean()) rng.int(u8) else "\xe2\x80\xa8\xc2\x85\xf3\xa0\n\\"[rng.uintLessThan(usize, 9)];
        var w: std.Io.Writer = .fixed(&out);
        try zlog.render.writeSafe(&w, in[0..n]);
        var it = (try std.unicode.Utf8View.init(w.buffered())).iterator();
        while (it.nextCodepoint()) |c| {
            try testing.expect(c >= 0x20 and !(c >= 0x7f and c < 0xa0));
            try testing.expect(c != 0x2028 and c != 0x2029 and c != 0x202e and c != 0x85);
        }
    }
}

test "JSON: attested and claimed apart, repeated names kept, not UTF-8 as numbers" {
    var buf: [entry.max_len]u8 = undefined;
    var out: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try zlog.render.json(&w, .system, 9007199254740993, &try sample(&buf, "a \"b\"\n\x00"));
    try testing.expectEqual(1, std.mem.countScalar(u8, w.buffered(), '\n'));
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer v.deinit();
    const o = v.value.object;
    try eqs("9007199254740993", o.get("seq").?.string);
    try eqs("2003-10-11T22:14:15.003000000Z", o.get("time").?.string);
    try eqs("a \"b\"\n\x00", o.get("message").?.string);
    try testing.expectEqual(77, o.get("pid").?.integer);
    try testing.expectEqual(null, o.get("tag"));
    try eqs("su", o.get("claimed").?.object.get("tag").?.string);
    try eqs("1", o.get("claimed").?.object.get("pid").?.string);
    const sd = o.get("structured").?.array.items;
    try testing.expectEqual(2, sd.len);
    try eqs("w", sd[1].array.items[1].string);

    w = .fixed(&out);
    try zlog.render.json(&w, .system, 1, &try sample(&buf, "\xffA"));
    const x = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer x.deinit();
    try testing.expectEqual(255, x.value.object.get("message").?.array.items[0].integer);
}

test "JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same" {
    var buf: [entry.max_len]u8 = undefined;
    var out: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const message = "a\x7f\u{9b}2J\u{85}\u{202e}x\u{2028}\u{feff}\u{e0041} \"\\ ä€𝄞";
    var b = entry.Builder.init(&buf, head);
    b.addMessage(message);
    b.add(.tag, "", "t\u{9b}m");
    b.add(.structured, "a@1 k", "\u{202e}v");
    try zlog.render.json(&w, .system, 1, &try entry.View.decode(b.finish()));
    var it = (try std.unicode.Utf8View.init(std.mem.trimEnd(u8, w.buffered(), "\n"))).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0...0x1f, 0x7f...0x9f, 0x202e, 0x2028, 0xfeff, 0xe0041 => return error.Raw,
        else => {},
    };
    try testing.expect(std.mem.find(u8, w.buffered(), "ä€𝄞") != null);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer v.deinit();
    const o = v.value.object;
    try eqs(message, o.get("message").?.string);
    try eqs("t\u{9b}m", o.get("claimed").?.object.get("tag").?.string);
    try eqs("\u{202e}v", o.get("structured").?.array.items[0].array.items[1].string);
}

test "filter" {
    var buf: [entry.max_len]u8 = undefined;
    const v = try sample(&buf, "x");
    const yes = [_]zlog.filter.Filter{ .{}, .{ .tag = "su" }, .{ .uid = 1001 }, .{ .severity = .err }, .{ .since = head.realtime, .until = head.realtime }, .{ .boot = head.boot } };
    for (yes) |f| try testing.expect(f.matches(&v));
    const no = [_]zlog.filter.Filter{ .{ .unit = "su" }, .{ .tag = "s" }, .{ .uid = 0 }, .{ .severity = .crit }, .{ .since = head.realtime + 1 }, .{ .until = head.realtime - 1 }, .{ .boot = @splat(0) }, .{ .kernel_only = true } };
    for (no) |f| try testing.expect(!f.matches(&v));
    try testing.expectEqual(.err, zlog.filter.parseSeverity("3").?);
    try testing.expectEqual(.warning, zlog.filter.parseSeverity("warn").?);
    try testing.expectEqual(null, zlog.filter.parseSeverity("8"));
}
