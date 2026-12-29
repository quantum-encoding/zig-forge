//! Tables that mean harm: each limit, and bytes at random.
const std = @import("std");
const acpi = @import("root.zig");
const load = @import("test_load.zig");
const wrap = load.wrap;
const t = std.testing;

fn run(limits: acpi.Limits, bytes: []const u8) !void {
    var i: acpi.Interpreter = try .init(t.allocator, limits, .{});
    defer i.deinit();
    try i.load(bytes, .nothing);
}

test "operators inside each other end at the limit" {
    const deep = comptime wrap("DSDT", 2, "\x08AAAA" ++ load.many(0x92, 300) ++ "\x01");
    try t.expectError(error.TooDeep, run(.{ .depth = 302 }, &deep));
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
        var i: acpi.Interpreter = try .init(t.allocator, .{ .size = 0xFFFF }, .{});
        defer i.deinit();
        try i.load(&b, .nothing);
        try t.expectEqual(error.TooBig, i.problems[0].why);
        try t.expectError(error.OutOfMemory, run(.{ .memory = 60_000 }, &b));
        // Without a name for it nobody copies it, which counts by itself.
        try t.expectError(error.TooLong, run(.{ .steps = 1000 }, &comptime wrap("DSDT", 2, c)));
    }
}
test "a long field ends at the limit, and not only after its last access" {
    const Counts = struct {
        n: usize = 0,
        fn read(ctx: ?*anyopaque, _: acpi.Place) error{Refused}!u64 {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.n += 1;
            return 0;
        }
    };
    var c: Counts = .{};
    // OperationRegion (REGN, SystemMemory, 0, 0x400), and FLDA, 1000 bytes of it, one at a time.
    const long = comptime wrap("DSDT", 2, "\x5B\x80REGN\x00\x00\x0B\x00\x04" ++ "\x5B\x81\x0DREGN\x01FLDA\x80\xF4\x01");
    var i: acpi.Interpreter = try .init(t.allocator, .{ .steps = 100 }, .{ .ctx = &c, .read = Counts.read });
    defer i.deinit();
    try i.load(&long, .nothing);
    try t.expectError(error.TooLong, i.begin(try i.named(i.space.root, "\\FLDA"), &.{}, .reads));
    try t.expect(c.n > 0 and c.n <= 100);
}
test "nothing is lost when memory ends, wherever that is" {
    const S = struct {
        fn one(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var i: acpi.Interpreter = try .init(gpa, .{}, .{});
            defer i.deinit();
            try i.load(bytes, .nothing);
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

/// Regions that answer with anything, and refuse now and then.
const Noise = struct {
    random: std.Random,
    clock: u64 = 0,
    fn of(ctx: ?*anyopaque) *Noise {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn read(ctx: ?*anyopaque, _: acpi.Place) error{Refused}!u64 {
        const r = of(ctx).random;
        return if (r.uintLessThan(u8, 50) == 0) error.Refused else r.int(u64);
    }
    fn write(ctx: ?*anyopaque, _: acpi.Place, _: u64) error{Refused}!void {
        if (of(ctx).random.uintLessThan(u8, 50) == 0) return error.Refused;
    }
    fn now(ctx: ?*anyopaque) u64 {
        return of(ctx).clock;
    }
};
/// Every name in it is evaluated, with arguments of any kind.
fn runAll(gpa: std.mem.Allocator, random: std.Random, tables: []const []const u8) !void {
    var noise: Noise = .{ .random = random };
    var i: acpi.Interpreter = try .init(gpa, .{ .steps = 20_000, .depth = 200, .memory = 4 << 20 }, .{ .ctx = &noise, .read = Noise.read, .write = Noise.write, .now = Noise.now });
    defer i.deinit();
    for (tables) |x| i.load(x, .nothing) catch |e| if (e == error.OutOfMemory) return e;
    var nodes: std.ArrayList(*acpi.namespace.Node) = .empty;
    defer nodes.deinit(t.allocator);
    var w = i.space.walk();
    while (w.next()) |n| try nodes.append(t.allocator, n);
    var word = "0x7f".*;
    const text = try i.heap.copyBytes(&word);
    defer i.heap.release(&text.head);
    for (nodes.items) |n| {
        const o = n.real().object;
        const count: usize = if (o == .method) o.method.arguments else 0;
        var arguments: [7]acpi.Value = undefined;
        for (&arguments) |*a| a.* = switch (random.uintLessThan(u8, 4)) {
            0 => .{ .integer = random.int(u64) },
            1 => .{ .string = text },
            2 => .{ .ref = .{ .node = n } },
            else => .{ .integer = random.uintLessThan(u8, 8) },
        };
        i.begin(n, arguments[0..count], .all) catch |e| if (e == error.OutOfMemory) return e else continue;
        for (0..100) |_| {
            switch (i.run() catch |e| if (e == error.OutOfMemory) return e else break) {
                .done => |v| {
                    i.drop(v);
                    break;
                },
                .again => |at| noise.clock = at,
            }
        } else i.stop();
    }
}
test "damaged bytecode is run, and ends" {
    var prng: std.Random.DefaultPrng = .init(0x5EED);
    const random = prng.random();
    const original = @embedFile("run");
    var bytes = original.*;
    for (0..3000) |_| {
        bytes = original.*;
        for (0..random.intRangeAtMost(u8, 0, 12)) |_| bytes[random.intRangeLessThan(usize, 36, bytes.len)] = random.int(u8);
        @import("test_load.zig").seal(&bytes);
        try runAll(t.allocator, random, &.{&bytes});
    }
}
test "nothing is lost when memory ends in the middle of a method" {
    var prng: std.Random.DefaultPrng = .init(7);
    var at: usize = 0;
    while (true) : (at += 1 + at / 40) {
        var failing: std.testing.FailingAllocator = .init(t.allocator, .{ .fail_index = at });
        runAll(failing.allocator(), prng.random(), &.{@embedFile("run")}) catch |e| {
            if (e != error.OutOfMemory) return e;
            continue;
        };
        if (!failing.has_induced_failure) break;
    }
}
