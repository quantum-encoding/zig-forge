//! Methods of tables/run.asl and QEMU's tables: what they give, and what they touch.
const std = @import("std");
const acpi = @import("root.zig");
const t = std.testing;
const wrap = @import("test_load.zig").wrap;

/// Regions of plain memory, and a line for everything that is asked of it.
const World = struct {
    memory: [0x2000]u8 = @splat(0),
    said: [4096]u8 = undefined,
    len: usize = 0,
    clock: u64 = 0,
    refuse: ?u64 = null,

    fn of(ctx: ?*anyopaque) *World {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn say(w: *World, comptime f: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(w.said[w.len..], f, args) catch "";
        w.len += s.len;
    }
    fn read(ctx: ?*anyopaque, at: acpi.Place) error{Refused}!u64 {
        const w = of(ctx);
        if (w.refuse == at.address) return error.Refused;
        var x: u64 = 0;
        for (0..at.bytes) |k| x |= @as(u64, w.memory[@intCast((at.address + k) % w.memory.len)]) << @intCast(8 * k);
        w.say("r{x}.{d} ", .{ at.address, at.bytes });
        return x;
    }
    fn write(ctx: ?*anyopaque, at: acpi.Place, x: u64) error{Refused}!void {
        const w = of(ctx);
        if (w.refuse == at.address) return error.Refused;
        for (0..at.bytes) |k| w.memory[@intCast((at.address + k) % w.memory.len)] = @truncate(x >> @intCast(8 * k));
        w.say("w{x}.{d}={x} ", .{ at.address, at.bytes, x });
    }
    fn now(ctx: ?*anyopaque) u64 {
        return of(ctx).clock;
    }
    fn notify(ctx: ?*anyopaque, node: *acpi.namespace.Node, x: u64) void {
        of(ctx).say("notify {s} {x} ", .{ node.name, x });
    }
    fn debug(ctx: ?*anyopaque, v: acpi.Value) void {
        of(ctx).say("debug {s} ", .{v.string.data});
    }
    fn host(w: *World) acpi.Host {
        return .{ .ctx = w, .read = read, .write = write, .now = now, .notify = notify, .debug = debug };
    }
};

const Bench = struct {
    world: World = .{},
    i: acpi.Interpreter = undefined,

    fn start(b: *Bench, limits: acpi.Limits, tables: []const []const u8) !void {
        b.i = try .init(t.allocator, limits, b.world.host());
        errdefer b.i.deinit();
        for (tables) |x| try b.i.load(x, .nothing);
        try t.expectEqual(0, b.i.problem_count);
        try t.expectEqual(0, b.world.len);
    }
    fn call(b: *Bench, path: []const u8, touch: acpi.Touch) !acpi.Value {
        b.world.len = 0;
        try b.i.begin(try b.i.named(b.i.space.root, path), &.{}, touch);
        while (true) switch (try b.i.run()) {
            .done => |v| return v,
            .again => |at| b.world.clock = @max(at, b.world.clock),
        };
    }
    fn gives(b: *Bench, path: []const u8, expected: []const u8) !void {
        const v = b.call(path, .all) catch |e| {
            std.debug.print("{s}: {t}\n", .{ path, e });
            return e;
        };
        defer b.i.drop(v);
        var buffer: [16384]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try text(&w, v, 0);
        t.expectEqualStrings(expected, w.buffered()) catch |e| {
            std.debug.print("^ {s}\n", .{path});
            return e;
        };
    }
    fn fails(b: *Bench, path: []const u8, expected: acpi.Error) !void {
        if (b.call(path, .all)) |v| {
            b.i.drop(v);
            std.debug.print("{s} fails not\n", .{path});
            return error.TestUnexpectedResult;
        } else |e| t.expectEqual(expected, e) catch |x| {
            std.debug.print("^ {s}\n", .{path});
            return x;
        };
    }
    fn does(b: *Bench, path: []const u8, expected: []const u8) !void {
        b.i.drop(try b.call(path, .all));
        t.expectEqualStrings(expected, std.mem.trimEnd(u8, b.world.said[0..b.world.len], " ")) catch |e| {
            std.debug.print("^ {s}\n", .{path});
            return e;
        };
    }
};
fn text(w: *std.Io.Writer, v: acpi.Value, depth: usize) !void {
    switch (v) {
        .integer => |x| try w.print("{x}", .{x}),
        .string => |s| try w.print("\"{s}\"", .{s.data}),
        .buffer => |s| try w.print("<{x}>", .{s.data}),
        .ref => |r| try w.print("ref {s}", .{r.node.name}),
        .package => |p| {
            if (depth == 8) return error.WriteFailed;
            try w.writeByte('[');
            for (p.items, 0..) |x, k| {
                if (k != 0) try w.writeByte(' ');
                try text(w, x, depth + 1);
            }
            try w.writeByte(']');
        },
        else => try w.print("{t}", .{v}),
    }
}
const RUN = @embedFile("run");

test "calls, loops and branches" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try b.gives("\\T001", "9");
    try b.gives("\\T002", "c");
    try b.gives("\\T003", "2");
    try b.gives("\\T004", "9");
    // Its name went away with the first call.
    try b.gives("\\T004", "9");
    try b.gives("\\T005", "375f00");
    try b.fails("\\T006", error.NoValue);
}
test "what never ends is ended, and leaves nothing behind" {
    var b: Bench = .{};
    try b.start(.{ .steps = 100_000 }, &.{RUN});
    defer b.i.deinit();
    const names = b.i.space.count;
    // The first round leaves the stacks as long as they have been; the second adds nothing.
    var used: [2]usize = undefined;
    for (&used) |*u| {
        try b.fails("\\T007", error.TooLong);
        try b.fails("\\T008", error.TooDeep);
        try b.fails("\\T04A", error.OutsideRegion);
        try b.fails("\\T053", error.BadLock);
        try t.expectEqual(names, b.i.space.count);
        u.* = b.i.memory.used;
    }
    try t.expectEqual(used[0], used[1]);
    try b.gives("\\T001", "9");
}
test "references" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try b.gives("\\T010", "4d");
    try b.gives("\\T011", "5");
    try b.gives("\\T012", "<010903>");
    try b.gives("\\T013", "1");
    try b.gives("\\T014", "5");
    try b.gives("\\T015", "7");
    try b.gives("\\T016", "1f0002");
    try b.gives("\\T017", "5");
    // A reference keeps what it leads to, also when its method has ended.
    try b.gives("\\T019", "3");
    try b.gives("\\T018", "[1 2 3 4 5 6 7 8 9 a]");
    // A ring of references: the end of the evaluation frees it, or the allocator complains.
    try b.gives("\\T01F", "1");
}
/// What the compiler does not write: Method (MAIN) with this body.
fn method(comptime body: []const u8) []const u8 {
    const b = comptime wrap("DSDT", 2, "\x14" ++ [_]u8{body.len + 6} ++ "MAIN\x00" ++ body);
    return &b;
}
test "a name made in a method has its value for itself" {
    var b: Bench = .{};
    // Local0 = Buffer (1) {5}; Name (NNNN, Local0); NNNN[0] = 9; Return (DerefOf (Local0[0]))
    try b.start(.{}, &.{method("\x70\x11\x04\x0A\x01\x05\x60" ++ "\x08NNNN\x60" ++ "\x70\x0A\x09\x88NNNN\x00\x00" ++ "\xA4\x83\x88\x60\x00\x00")});
    defer b.i.deinit();
    try b.gives("\\MAIN", "5");
}
test "what a package has no place for is given back" {
    var b: Bench = .{};
    // Local0 = Package (1) {1, "a"}; Return (5)
    try b.start(.{}, &.{method("\x70\x12\x06\x01\x01\x0Da\x00\x60" ++ "\xA4\x0A\x05")});
    defer b.i.deinit();
    try b.gives("\\MAIN", "5");
    const used = b.i.memory.used;
    try b.gives("\\MAIN", "5");
    try t.expectEqual(used, b.i.memory.used);
}
test "references that lead to each other are seen" {
    var b: Bench = .{};
    // Local0 = RefOf (Local1); Local1 = RefOf (Local0); Return (ObjectType (Local0))
    try b.start(.{}, &.{method("\x70\x71\x61\x60" ++ "\x70\x71\x60\x61" ++ "\xA4\x8E\x60")});
    defer b.i.deinit();
    try b.fails("\\MAIN", error.Circular);
}
test "operators and conversions, as acpiexec has them" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    for ([_][2][]const u8{
        .{ "20", "20" },                     .{ "21", "\"n=000000000000002A\"" }, .{ "22", "<01000000000000000200000000000000>" },
        .{ "23", "<01020304787900>" },       .{ "24", "\"0x2A\"" },               .{ "25", "\"1,2,3,4\"" },
        .{ "26", "2a" },                     .{ "27", "42" },                     .{ "28", "1234" },
        .{ "29", "4d2" },                    .{ "2A", "\"cde\"" },                .{ "2B", "\"AB\"" },
        .{ "2C", "a" },                      .{ "2D", "<01020304>" },             .{ "2E", "10" },
        .{ "2F", "2" },                      .{ "30", "705" },                    .{ "31", "23" },
        .{ "33", "\"abc[Device Object]\"" }, .{ "34", "0" },                      .{ "35", "ffffffffffffffff" },
    }) |x| {
        var path = "\\T0__".*;
        @memcpy(path[3..], x[0]);
        try b.gives(&path, x[1]);
    }
    try b.fails("\\T032", error.DivideByZero);
}
test "32 bits when the DSDT is of revision 1" {
    var old = RUN.*;
    old[8] = 1;
    @import("test_load.zig").seal(&old);
    var b: Bench = .{};
    try b.start(.{}, &.{&old});
    defer b.i.deinit();
    try b.gives("\\T021", "\"n=0000002A\"");
    try b.gives("\\T022", "<0100000002000000>");
    try b.gives("\\T035", "ffffffff");
}
test "fields: every access, its width and its order" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try b.does("\\T040", "r1000.1 w1000.1=a0 r1000.1");
    try b.does("\\T041", "w1001.1=23 r1002.1 w1002.1=1 r1001.1 r1002.1");
    try b.does("\\T042", "w1008.4=fffffff5");
    try b.does("\\T043", "w100c.4=5");
    try b.does("\\T045", "w1003.1=3 w1004.1=22 w1003.1=4 w1004.1=11");
    try b.does("\\T046", "w1006.1=3 w1007.1=7");
    try b.gives("\\T044", "<010203000000000000000000>");
    try b.gives("\\T047", "<01aabb04>");
    try b.gives("\\T048", "<a0>");
    try b.does("\\T049", "w101c.2=1 w101f.1=2");
    try b.gives("\\T04B", "2");
    try b.fails("\\T04C", error.Refused);
}
test "the embedder says how far it goes" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try t.expectError(error.NotAllowed, b.call("\\FA", .nothing));
    try t.expectError(error.NotAllowed, b.call("\\T040", .reads));
    try t.expectError(error.NotAllowed, b.call("\\IX2", .reads));
    try t.expectError(error.NotAllowed, b.call("\\BKF", .reads));
    for (b.world.memory) |x| try t.expectEqual(0, x);
    b.i.drop(try b.call("\\FA", .reads));
    b.world.refuse = 0x1000;
    try b.fails("\\FA", error.Refused);
    // A table of the interpreter's own is no hardware.
    b.i.drop(try b.call("\\T04B", .nothing));
}
test "time, locks and events" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try b.gives("\\T050", "14");
    try b.gives("\\T051", "1");
    try b.gives("\\T052", "1");
    try b.fails("\\T053", error.BadLock);
    // The evaluation that failed has given back what it held.
    try b.gives("\\T052", "1");
    try b.fails("\\T054", error.NotHeld);
    try b.gives("\\T055", "ff");
    try b.fails("\\T056", error.WaitsForever);
    try b.fails("\\T05A", error.TooLong);
    try b.does("\\T057", "notify DEV0 81 debug said");
    try b.gives("\\T058", "ffffffffffffffff");
    try b.fails("\\T059", error.Fatal);
}
test "what tables rely on beyond the specification" {
    var b: Bench = .{};
    try b.start(.{}, &.{RUN});
    defer b.i.deinit();
    try b.gives("\\T060", "78");
    try b.gives("\\T061", "11");
    try b.gives("\\T062", "55");
    try b.gives("\\T063", "7");
    try b.gives("\\T064", "\"0000000000000320\"");
    try b.fails("\\T065", error.BadResource);
    try b.gives("\\T066", "<2202002204007900>");
}
test "QEMU: how it is switched off, and where its interrupts go" {
    inline for (.{ "qemu-q35-dsdt", "qemu-pc-dsdt" }) |name| {
        var b: Bench = .{};
        try b.start(.{}, &.{@embedFile(name)});
        defer b.i.deinit();
        try b.gives("\\_S5", "[0 0 0 0]");
        const v = try b.call("\\_SB.PCI0._PRT", .all);
        defer b.i.drop(v);
        try t.expectEqual(128, v.package.items.len);
        const line = v.package.items[4 * 3 + 1].package.items;
        try t.expectEqual(0x3FFFF, line[0].integer);
        try t.expectEqual(1, line[1].integer);
    }
}
test "the devices are started from the outside in, the absent ones not at all" {
    var b: Bench = .{};
    try b.start(.{}, &.{@embedFile("start")});
    defer b.i.deinit();
    var s: acpi.start.Start = .{ .i = &b.i };
    var waits: usize = 0;
    while (true) switch (try s.run()) {
        .done => break,
        .again => |at| {
            waits += 1;
            b.world.clock = at;
        },
    };
    try t.expectEqualStrings("debug root debug sb debug pci reg debug card reg debug pci debug card debug in half debug slow ", b.world.said[0..b.world.len]);
    try t.expectEqual(1, waits);
    try t.expectEqual(1, s.failed);
}
test "which PCI device a region is in" {
    var b: Bench = .{};
    try b.start(.{}, &.{@embedFile("start")});
    defer b.i.deinit();
    const card = try acpi.start.pci(&b.i.space, try b.i.named(b.i.space.root, "\\_SB.PCI0.BRDG.CARD.CFG"));
    try t.expectEqual(1, card.segment);
    try t.expectEqual(0x40, card.bus);
    try t.expectEqual(2, card.len);
    try t.expectEqual(0x1C, card.path[0].device);
    try t.expectEqual(3, card.path[0].function);
    try t.expectEqual(0, card.path[1].device);
    try t.expectEqual(1, card.path[1].function);
    const root = try acpi.start.pci(&b.i.space, try b.i.named(b.i.space.root, "\\_SB.PCI0.HOST"));
    try t.expectEqual(1, root.len);
    try t.expectEqual(0, @as(u32, @bitCast(root.path[0])));
    try t.expectError(error.IsMethod, acpi.start.pci(&b.i.space, try b.i.named(b.i.space.root, "\\_SB.PCI0.ASKS.CFG")));
    try t.expectError(error.NotFound, acpi.start.pci(&b.i.space, try b.i.named(b.i.space.root, "\\_SB.EC0.ERAM")));
}
