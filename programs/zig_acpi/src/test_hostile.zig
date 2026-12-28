//! Tables that mean harm: each limit, and bytes at random.
const std = @import("std");
const acpi = @import("root.zig");
const load = @import("test_load.zig");
const wrap = load.wrap;
const t = std.testing;

fn run(limits: acpi.Limits, bytes: []const u8) !void {
    var i: acpi.Interpreter = try .init(t.allocator, limits);
    defer i.deinit();
    try i.load(bytes);
}

test "operators inside each other end at the limit" {
    const deep = comptime wrap("DSDT", 2, "\x08AAAA" ++ load.many(0x92, 300) ++ "\x01");
    try t.expectError(error.TooDeep, run(.{}, &deep));
    try run(.{ .depth = 303 }, &deep);
}
test "names end at the limit" {
    const two = comptime wrap("DSDT", 2, "\x08AAAA\x01\x08BBBB\x01");
    // The root and the nine that are always there.
    try run(.{ .names = 12 }, &two);
    try t.expectError(error.TooMany, run(.{ .names = 11 }, &two));
}
test "steps end at the limit" {
    const long = comptime wrap("DSDT", 2, load.many(0xA3, 1000));
    try run(.{ .steps = 3000 }, &long);
    try t.expectError(error.TooLong, run(.{ .steps = 1000 }, &long));
}
test "searching counts" {
    // 200 names, each looked for among all before it.
    const many = comptime blk: {
        @setEvalBranchQuota(100_000);
        var c: []const u8 = "";
        for (0..200) |n| c = c ++ "\x08N" ++ std.fmt.comptimePrint("{d:0>3}", .{n}) ++ "\x01";
        break :blk wrap("DSDT", 2, c);
    };
    try run(.{ .steps = 3000 }, &many);
    try t.expectError(error.TooLong, run(.{ .steps = 1500 }, &many));
}
test "a buffer and a package count by their size and end at the limit" {
    // Buffer (0x10000) {} and Package (0x10000) {}, for nobody.
    inline for (.{ "\x11\x06\x0C\x00\x00\x01\x00", "\x13\x06\x0C\x00\x00\x01\x00" }) |c| {
        const b = comptime wrap("DSDT", 2, "\x08AAAA" ++ c);
        try run(.{}, &b);
        try t.expectError(error.TooLong, run(.{ .steps = 1000 }, &b));
        var i: acpi.Interpreter = try .init(t.allocator, .{ .size = 0xFFFF });
        defer i.deinit();
        try i.load(&b);
        try t.expectEqual(error.TooBig, i.problems[0].why);
        try t.expectError(error.OutOfMemory, run(.{ .memory = 60_000 }, &b));
    }
}
test "nothing is lost when memory ends, wherever that is" {
    const S = struct {
        fn one(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var i: acpi.Interpreter = try .init(gpa, .{});
            defer i.deinit();
            try i.load(bytes);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, S.one, .{@as([]const u8, @embedFile("kinds"))});
}
test "a table cut anywhere" {
    const whole = @embedFile("kinds");
    var b: [whole.len]u8 = undefined;
    for (36..whole.len) |n| {
        @memcpy(b[0..n], whole[0..n]);
        std.mem.writeInt(u32, b[4..8], @intCast(n), .little);
        load.seal(b[0..n]);
        run(.{}, b[0..n]) catch {};
    }
}
test "bytes changed at random" {
    const from = [_][]const u8{ @embedFile("kinds"), @embedFile("qemu-q35-dsdt"), @embedFile("qemu-virt-dsdt") };
    var random = std.Random.DefaultPrng.init(0x5EED);
    const r = random.random();
    var b: [16384]u8 = undefined;
    for (0..3000) |round| {
        const f = from[if (round % 8 < 6) 0 else round % 8 - 5];
        @memcpy(b[0..f.len], f);
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| b[r.intRangeLessThan(usize, 36, f.len)] = switch (r.int(u2)) {
            0 => 0xFF,
            // An operator that is there already.
            1 => b[r.intRangeLessThan(usize, 36, f.len)],
            else => r.int(u8),
        };
        load.seal(b[0..f.len]);
        run(.{ .steps = 100_000, .memory = 4 << 20 }, b[0..f.len]) catch {};
    }
}
