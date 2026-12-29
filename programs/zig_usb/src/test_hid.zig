//! Report descriptors and input decoding: hid-tools' answers, the specification's examples,
//! and programs no device should send.

const std = @import("std");
const usb = @import("root.zig");
const report = usb.hid_report;
const input = usb.input;
const bench = @import("testing/bench.zig");
const hid_check = @import("testing/hid_check.zig");
const testing = std.testing;
const gpa = testing.allocator;

test "every value where hid-tools finds it" {
    var diag: std.ArrayList(u8) = .empty;
    defer diag.deinit(gpa);
    const t = hid_check.check(gpa, @embedFile("hid_vectors"), &diag) catch |e| {
        std.debug.print("{s}\n", .{diag.items});
        return e;
    };
    try testing.expectEqual(18, t.descriptors);
    try testing.expect(t.reports > 100 and t.values > 1500);
}

const Trace = struct {
    text: std.ArrayList(u8) = .empty,
    fn sink(self: *Trace) input.Sink {
        return .{ .ctx = self, .call = call };
    }
    fn call(ctx: *anyopaque, e: input.Event) void {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        switch (e) {
            .key => |k| self.text.print(gpa, "{s}{x} ", .{ if (k.down) "+" else "-", k.usage }) catch @panic("oom"),
            .pointer => |p| self.text.print(gpa, "[{x} {d},{d} w{d} p{d}] ", .{ p.buttons, p.dx, p.dy, p.wheel, p.pan }) catch @panic("oom"),
        }
    }
    fn expect(self: *Trace, s: []const u8) !void {
        try testing.expectEqualStrings(s, std.mem.trimEnd(u8, self.text.items, " "));
        self.text.clearRetainingCapacity();
    }
};

test "boot keyboard: modifiers, rollover, order (HID 1.11 appendix C)" {
    var d = try report.parse(gpa, &report.boot_keyboard);
    defer d.deinit(gpa);
    try testing.expectEqual(8, d.longest(.input));
    try testing.expectEqual(1, d.longest(.output));
    var t: Trace = .{};
    defer t.text.deinit(gpa);
    var k: input.Decoder = .{};
    k.feed(&d, &.{ 2, 0, 4, 0, 0, 0, 0, 0 }, t.sink());
    try t.expect("+700e1 +70004");
    k.feed(&d, &.{ 2, 0, 4, 5, 0, 0, 0, 0 }, t.sink());
    try t.expect("+70005");
    // Too many keys: the array says nothing, the modifiers still count.
    k.feed(&d, &.{ 0, 0, 1, 1, 1, 1, 1, 1 }, t.sink());
    try t.expect("-700e1");
    k.feed(&d, &.{ 0, 0, 5, 0, 0, 0, 0, 0 }, t.sink());
    try t.expect("-70004");
    k.feed(&d, &.{ 0, 0, 0 }, t.sink()); // cut short: the key held is not let go
    try t.expect("");
    k.releaseAll(t.sink());
    try t.expect("-70005");
}

test "a usage page written after its usages covers them, as Linux has it" {
    // Consumer page in force, usage 30, 31, then Generic Desktop, then the item.
    var d = try report.parse(gpa, &.{ 0x05, 0x0c, 0x09, 0x30, 0x09, 0x31, 0x05, 0x01, 0x75, 8, 0x95, 2, 0x81, 6 });
    defer d.deinit(gpa);
    try testing.expectEqual(0x10030, d.usage(d.fields[0], 0).?);
    try testing.expectEqual(0x10031, d.usage(d.fields[0], 1).?);
}

test "boot mouse" {
    var d = try report.parse(gpa, &report.boot_mouse);
    defer d.deinit(gpa);
    var t: Trace = .{};
    defer t.text.deinit(gpa);
    var m: input.Decoder = .{};
    m.feed(&d, &.{ 5, 0x7f, 0x81 }, t.sink());
    m.feed(&d, &.{ 5, 0, 0 }, t.sink()); // nothing new
    m.feed(&d, &.{ 0, 0, 0x80 }, t.sink()); // -128 is outside the logical range: no data
    try t.expect("[5 127,-127 w0 p0] [0 0,0 w0 p0]");
}

test "media keys, one report id among several" {
    // A consumer-control array of one 16-bit usage, as multimedia keyboards send on id 3.
    const desc = [_]u8{ 0x05, 0x0c, 0x09, 0x01, 0xa1, 0x01, 0x85, 0x03, 0x19, 0x00, 0x2a, 0x3c, 0x02, 0x15, 0x00, 0x26, 0x3c, 0x02, 0x95, 0x01, 0x75, 0x10, 0x81, 0x00, 0xc0 };
    var d = try report.parse(gpa, &desc);
    defer d.deinit(gpa);
    var t: Trace = .{};
    defer t.text.deinit(gpa);
    var k: input.Decoder = .{};
    k.feed(&d, &.{ 3, 0xe9, 0 }, t.sink()); // volume up
    k.feed(&d, &.{ 4, 0, 0 }, t.sink()); // some other report
    k.feed(&d, &.{ 3, 0xea, 0 }, t.sink());
    k.feed(&d, &.{ 3, 0, 0 }, t.sink());
    try t.expect("+c00e9 -c00e9 +c00ea -c00ea");
}

test "LEDs go out in the layout the device asks for" {
    var d = try report.parse(gpa, &report.boot_keyboard);
    defer d.deinit(gpa);
    var out: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0b010}, input.ledReport(&d, .{ .caps_lock = true }, &out).?.bytes);
    try testing.expectEqualSlices(u8, &.{0b101}, input.ledReport(&d, .{ .num_lock = true, .scroll_lock = true }, &out).?.bytes);
    var m = try report.parse(gpa, &report.boot_mouse);
    defer m.deinit(gpa);
    try testing.expectEqual(null, input.ledReport(&m, .{}, &out));
}

test "through the stack: LEDs, absolute pointer, boot fallback" {
    var b: bench.Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.plug(1, kb.device());
    b.run(300);
    try testing.expectEqual(usb.input.Info{ .source = 0, .device = 0, .keyboard = true, .pointer = false }, b.log.inputs[0].?);
    kb.push(&.{ 0, 0, 0x39, 0, 0, 0, 0, 0 });
    b.run(3);
    b.host.setLeds(b.log.last_key_source, .{ .caps_lock = true });
    b.run(3);
    try testing.expectEqual(2, kb.leds);
    b.host.setLeds(200, .{}); // no such keyboard
    b.log.text.clearRetainingCapacity();

    // A mouse whose report descriptor is rubbish still speaks the boot protocol.
    var ms = bench.mouse();
    ms.std_.report = &.{ 0xc0, 0xc0 };
    b.hc.plug(2, ms.device());
    b.run(300);
    try testing.expectEqual(0, ms.protocol.?);
    try testing.expectEqual(usb.input.Info{ .source = 1, .device = 1, .keyboard = false, .pointer = true }, b.log.inputs[1].?);
    ms.push(&.{ 1, 3, 4 });
    b.run(3);
    try b.log.expect("+ 093a:2510 port 2 route 0 low\nmove 3,4 buttons 1 wheel 0\n");
}

test "a report filled up to a whole packet; what came and what failed is counted" {
    var b: bench.Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var ms = bench.mouse();
    b.hc.plug(1, ms.device());
    b.run(300);
    b.log.text.clearRetainingCapacity();
    ms.push(&.{ 1, 3, 4, 0, 0, 0, 0, 0 });
    b.run(3);
    try b.log.expect("move 3,4 buttons 1 wheel 0\n");
    try testing.expectEqual(1, b.host.hids[0].received);
    try testing.expectEqual(0, b.host.hids[0].failed);
    ms.fail_with = .stall;
    ms.fail_count = 1;
    b.run(100);
    ms.push(&.{ 0, 1, 0 });
    b.run(3);
    try testing.expectEqual(2, b.host.hids[0].received);
    try testing.expectEqual(1, b.host.hids[0].failed);
    try testing.expectEqual(.stalled, b.host.hids[0].last_failure);
}

test "descriptors that would exhaust or confuse the parser" {
    const Case = struct { e: report.Error, b: []const u8 };
    const cases = [_]Case{
        .{ .e = error.Truncated, .b = &.{0x05} },
        .{ .e = error.Truncated, .b = &.{ 0x27, 1, 2, 3 } },
        .{ .e = error.Truncated, .b = &.{ 0xfe, 9, 0, 1 } },
        .{ .e = error.Unbalanced, .b = &.{0xc0} },
        .{ .e = error.Unbalanced, .b = &.{ 0xa1, 1 } },
        .{ .e = error.Unbalanced, .b = &.{0xb4} }, // pop
        .{ .e = error.BadValue, .b = &.{ 0x85, 0 } }, // report id 0
        .{ .e = error.BadValue, .b = &.{ 0x76, 1, 1 } }, // 257 bits
        .{ .e = error.BadValue, .b = &.{ 0x19, 5, 0x29, 4 } }, // usages backwards
        .{ .e = error.TooComplex, .b = &.{ 0x97, 0xff, 0xff, 0xff, 0xff } },
        .{ .e = error.TooComplex, .b = &.{ 0x75, 32, 0x96, 0xff, 0xff, 0x81, 2 } },
    };
    for (cases) |c| try testing.expectError(c.e, report.parse(gpa, c.b));
    const deep: [100]u8 = @splat(0xa0);
    try testing.expectError(error.TooComplex, report.parse(gpa, &deep));
    const push: [9]u8 = @splat(0xa4);
    try testing.expectError(error.TooComplex, report.parse(gpa, &push));
    var usages: [2 * 600]u8 = undefined;
    for (0..600) |i| usages[i * 2 ..][0..2].* = .{ 0x09, 1 };
    try testing.expectError(error.TooComplex, report.parse(gpa, &usages));
    var fields: [4 + 4 * 600]u8 = undefined;
    fields[0..4].* = .{ 0x75, 1, 0x95, 1 };
    for (0..600) |i| fields[4 + i * 4 ..][0..4].* = .{ 0x09, 1, 0x81, 2 };
    try testing.expectError(error.TooComplex, report.parse(gpa, &fields));
}

fn abuse(bytes: []const u8, report_bytes: []const u8) !bool {
    var d = report.parse(gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return false,
    };
    defer d.deinit(gpa);
    var t: Trace = .{};
    defer t.text.deinit(gpa);
    var k: input.Decoder = .{};
    k.feed(&d, report_bytes, t.sink());
    k.feed(&d, report_bytes[report_bytes.len / 2 ..], t.sink());
    k.releaseAll(t.sink());
    // Whatever went down came up.
    try testing.expectEqual(std.mem.count(u8, t.text.items, "+"), blk: {
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, t.text.items, ' ');
        while (it.next()) |w| n += @intFromBool(w[0] == '-' and std.mem.findScalar(u8, w, ',') == null);
        break :blk n;
    });
    var out: [64]u8 = undefined;
    if (input.ledReport(&d, .{ .kana = true }, &out)) |r| try testing.expect(r.bytes.len <= 64);
    return true;
}

test "hostile: mutated real descriptors, random reports" {
    var prng: std.Random.DefaultPrng = .init(0x6869_6421);
    const r = prng.random();
    var corpus: std.ArrayList([]const u8) = .empty;
    defer corpus.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, @embedFile("hid_vectors"), '\n');
    while (lines.next()) |l| if (l[0] == 'R') try corpus.append(gpa, l[2..]);
    var parsed: usize = 0;
    for (0..15_000) |_| {
        var buf: [2048]u8 = undefined;
        const b = try std.fmt.hexToBytes(&buf, corpus.items[r.uintLessThan(usize, corpus.items.len)]);
        for (0..r.uintLessThan(usize, 5)) |_| b[r.uintLessThan(usize, b.len)] = if (r.boolean()) r.int(u8) else 0xff;
        var rep: [64]u8 = undefined;
        r.bytes(&rep);
        if (r.boolean()) rep[0] = r.uintLessThan(u8, 8);
        if (try abuse(b, rep[0..r.uintAtMost(usize, 64)])) parsed += 1;
    }
    try testing.expect(parsed > 3_000);
}

test "fuzz: report descriptors and reports" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var rep: [64]u8 = undefined;
            const m = smith.slice(&rep);
            _ = try abuse(buf[0..n], rep[0..m]);
        }
    }.one, .{});
}

test "key arrays: too long ones are left out, and ranges may cross into the next page" {
    var t: Trace = .{};
    defer t.text.deinit(gpa);
    var bytes: [300]u8 = @splat(0);
    bytes[0] = 4;
    for ([_]u8{ 255, 44 }, [_]u8{ 0, 1 }, [_][]const u8{ "+70004", "" }) |low, high, expected| {
        var d = try report.parse(gpa, &.{ 5, 1, 9, 6, 0xa1, 1, 5, 7, 0x15, 0, 0x26, 0xff, 0, 0x19, 0, 0x29, 0xff, 0x75, 8, 0x96, low, high, 0x81, 0, 0xc0 });
        defer d.deinit(gpa);
        var k: input.Decoder = .{};
        k.feed(&d, &bytes, t.sink());
        try t.expect(expected);
    }
    // 7:0005 to 8:0003, a value past the keyboard page and back.
    var d = try report.parse(gpa, &.{ 5, 1, 9, 6, 0xa1, 1, 0x15, 0, 0x26, 0xff, 0, 0x1b, 5, 0, 7, 0, 0x2b, 3, 0, 8, 0, 0x75, 8, 0x95, 1, 0x81, 0, 0xc0 });
    defer d.deinit(gpa);
    var k: input.Decoder = .{};
    k.feed(&d, &.{2}, t.sink());
    k.feed(&d, &.{0}, t.sink());
    try t.expect("+70007 -70007 +70005");
}

test "the usage of any element, looked up and walked to" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..200) |_| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        try b.appendSlice(gpa, &.{ 5, 1, 9, 6, 0xa1, 1, 0x15, 0, 0x26, 0xff, 0x7f, 0x75, 16, 0x95, 2, 5, 7 });
        var total: u32 = 0;
        for (0..r.intRangeAtMost(usize, 1, 40)) |_| {
            const first = r.int(u8);
            const last = r.intRangeAtMost(u8, first, 255);
            if (r.boolean()) {
                try b.appendSlice(gpa, &.{ 0x19, first, 0x29, last });
                total += @as(u32, last - first) + 1;
            } else {
                try b.appendSlice(gpa, &.{ 9, first });
                total += 1;
            }
        }
        try b.appendSlice(gpa, &.{ 0x81, 0, 0xc0 });
        var d = try report.parse(gpa, b.items);
        defer d.deinit(gpa);
        var walk = d.walk(d.fields[0]);
        for (0..total) |i| try testing.expectEqual(walk.next().?, d.usage(d.fields[0], @intCast(i)).?);
        try testing.expectEqual(null, d.usage(d.fields[0], total));
        try testing.expectEqual(null, d.usage(d.fields[0], std.math.maxInt(u32)));
    }
}
