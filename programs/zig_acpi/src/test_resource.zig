//! Resource lists, and what a touchpad's methods say when nothing they write reaches the machine.
const std = @import("std");
const acpi = @import("root.zig");
const t = std.testing;
const List = acpi.resource.List;
const TABLE = @embedFile("touchpad");

/// 4 KB of the firmware's memory at 1000 hex, and the registers of the chipset's pins. No write is served.
const Machine = struct {
    memory: [0x1000]u8 = @splat(0),
    /// Whether a register may be read, for the test that wants to know what is lost.
    registers: bool = false,
    kept: usize = 0,
    refused: ?u64 = null,

    fn of(ctx: ?*anyopaque) *Machine {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn plain(ctx: ?*anyopaque, address: u64, bytes: u8) bool {
        return (address >= 0x1000 and address + bytes <= 0x2000) or of(ctx).registers;
    }
    fn read(ctx: ?*anyopaque, at: acpi.Place) error{Refused}!u64 {
        if (at.space != 0 or at.address >= 0x2000) return 0;
        var x: u64 = 0;
        for (0..at.bytes) |k| x |= @as(u64, of(ctx).memory[@intCast(at.address - 0x1000 + k)]) << @intCast(8 * k);
        return x;
    }
    fn write(_: ?*anyopaque, _: acpi.Place, _: u64) error{Refused}!void {
        @panic("a write reached the machine");
    }
    fn said(ctx: ?*anyopaque, what: acpi.Shadow.What, at: acpi.Place, _: u64) void {
        if (what == .kept) of(ctx).kept += 1 else of(ctx).refused = at.address;
    }
};
const Claim = struct { failed: usize, status: u64, descriptor: u64, address: u16, speed: u32, pin: u16 };

/// What a kernel would do to find the touchpad.
fn ask(gpa: std.mem.Allocator, m: *Machine) !Claim {
    var shadow: acpi.Shadow = .{ .gpa = gpa, .machine = .{ .ctx = m, .read = Machine.read, .write = Machine.write }, .plain = Machine.plain, .said = Machine.said };
    defer shadow.deinit();
    var i: acpi.Interpreter = try .init(gpa, .{}, shadow.of());
    defer i.deinit();
    try i.load(TABLE, .nothing);
    var s: acpi.start.Start = .{ .i = &i };
    while (try s.run() != .done) {}

    const pad = "\\_SB_.I2C1.TPD0.";
    const root = i.space.root;
    const status = try i.evaluate(try i.named(root, pad ++ "_STA"), &.{}, .all);
    // 3cdff6f7-4267-4555-ad05-b30a3d8938de, as it is in memory.
    const id = try i.evaluate(try i.named(root, "\\UUID"), &.{}, .all);
    defer i.drop(id);
    const descriptor = try i.evaluate(try i.named(root, pad ++ "_DSM"), &.{ id, .{ .integer = 1 }, .{ .integer = 1 }, .{ .integer = 0 } }, .all);
    const list = try i.evaluate(try i.named(root, pad ++ "_CRS"), &.{}, .all);
    defer i.drop(list);
    var l: List = .{ .bytes = list.buffer.data };
    const bus = (try l.next()).?.i2c;
    try t.expectEqualStrings("\\_SB.I2C1", bus.controller);
    const pins = (try l.next()).?.gpio_int;
    try t.expectEqualStrings("\\_SB.GPI0", pins.controller);
    try t.expectEqual(1, pins.count());
    try t.expectEqual(null, try l.next());
    return .{ .failed = s.failed, .status = status.integer, .descriptor = descriptor.integer, .address = bus.address, .speed = bus.speed, .pin = pins.pin(0) };
}

test "a touchpad's methods write into the shadow alone, and read it there" {
    var m: Machine = .{ .registers = true };
    m.memory[2] = 1;
    m.memory[3] = 0x42;
    const before = m.memory;
    try t.expectEqual(Claim{ .failed = 0, .status = 0xF, .descriptor = 0x20, .address = 0x2C, .speed = 400_000, .pin = 0x42 }, try ask(t.allocator, &m));
    try t.expectEqualSlices(u8, &before, &m.memory);
    // The version of the system, and the pin.
    try t.expectEqual(2, m.kept);
    try t.expectEqual(null, m.refused);
}

test "a register is not read: its method ends there, and what it had not set yet stays unset" {
    var m: Machine = .{};
    m.memory[2] = 1;
    m.memory[3] = 0x42;
    try t.expectEqual(Claim{ .failed = 1, .status = 0xF, .descriptor = 0, .address = 0, .speed = 100_000, .pin = 0x42 }, try ask(t.allocator, &m));
    try t.expectEqual(0xFD6E_0008, m.refused);
}

test "no memory anywhere on the way" {
    var m: Machine = .{ .registers = true };
    m.memory[2] = 1;
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn f(gpa: std.mem.Allocator, x: *Machine) !void {
            // A write that finds no memory is refused, and the claim is another one: that is no leak.
            _ = ask(gpa, x) catch |e| return if (e == error.OutOfMemory) e else error.OutOfMemory;
        }
    }.f, .{&m});
}

test "the shadow, access by access" {
    var m: Machine = .{};
    var i: acpi.Interpreter = try .init(t.allocator, .{}, .{});
    defer i.deinit();
    const node = i.space.root;
    var s: acpi.Shadow = .{ .gpa = t.allocator, .machine = .{ .ctx = &m, .read = Machine.read, .write = Machine.write }, .plain = Machine.plain, .said = Machine.said, .most = 6 };
    defer s.deinit();
    const h = s.of();
    const at = struct {
        fn at(n: *acpi.namespace.Node, space: u8, address: u64, bytes: u8) acpi.Place {
            return .{ .space = space, .region = n, .address = address, .bytes = bytes };
        }
    }.at;
    std.mem.writeInt(u64, m.memory[0..8], 0x1122334455667788, .little);
    // Two bytes of eight are its own.
    try h.write.?(h.ctx, at(node, 0, 0x1002, 2), 0xABCD);
    try t.expectEqual(0x11223344ABCD7788, try h.read.?(h.ctx, at(node, 0, 0x1000, 8)));
    try t.expectEqual(0xAB, try h.read.?(h.ctx, at(node, 0, 0x1003, 1)));
    // Memory is the same through every region.
    const other = i.space.child(node, "_SB_".*).?;
    try t.expectEqual(0xAB, try h.read.?(h.ctx, at(other, 0, 0x1003, 1)));
    // The same address of another device in PCI configuration is another place.
    try h.write.?(h.ctx, at(node, 2, 0x40, 4), 7);
    try t.expectEqual(7, try h.read.?(h.ctx, at(node, 2, 0x40, 4)));
    try t.expectEqual(0, try h.read.?(h.ctx, at(other, 2, 0x40, 4)));
    try t.expectError(error.Refused, h.read.?(h.ctx, at(node, 2, 0xFFE, 4)));
    // A port that was written does not answer.
    try h.write.?(h.ctx, at(node, 1, 0x70, 1), 0x0A);
    try t.expectError(error.Refused, h.read.?(h.ctx, at(node, 1, 0x70, 1)));
    try t.expectError(error.Refused, h.read.?(h.ctx, at(node, 3, 0, 1)));
    try t.expectError(error.Refused, h.read.?(h.ctx, at(node, 0, 0x1FFE, 4)));
    try t.expectError(error.Refused, h.read.?(h.ctx, at(node, 0, std.math.maxInt(u64), 8)));
    // Full.
    m.refused = null;
    try t.expectError(error.Refused, h.write.?(h.ctx, at(node, 0, 0x1100, 1), 1));
    try t.expectEqual(0x1100, m.refused);
}

test "an item whose fields point to the wrong place" {
    // One pin, 5, and the name "AB", between the item's 23 bytes and its end.
    const good = [_]u8{ 0x8C, 25, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 23, 0, 0, 25, 0, 0, 0, 0, 0, 5, 0, 'A', 'B', 0, 0x79, 0 };
    var l: List = .{ .bytes = &good };
    const pins = (try l.next()).?.gpio_int;
    try t.expect(pins.count() == 1 and pins.pin(0) == 5);
    try t.expectEqualStrings("AB", pins.controller);
    try t.expectEqual(null, try l.next());
    // Where, and the byte there: the pins inside the item's own fields, behind the name, and one and a half
    // of them; the name behind the item; a name without an end.
    for ([_][2]u8{ .{ 14, 21 }, .{ 14, 27 }, .{ 17, 26 }, .{ 17, 29 }, .{ 27, 'C' } }) |x| {
        var bad = good;
        bad[x[0]] = x[1];
        l = .{ .bytes = &bad };
        try t.expectError(error.BadResource, l.next());
    }
}

test "the kinds of resources" {
    var i: acpi.Interpreter = try .init(t.allocator, .{}, .{});
    defer i.deinit();
    try i.load(TABLE, .nothing);
    const v = try i.evaluate(try i.named(i.space.root, "\\_SB_.I2C1.KIND._CRS"), &.{}, .nothing);
    defer i.drop(v);
    const bytes = v.buffer.data;
    var l: List = .{ .bytes = bytes };
    try t.expectEqual(0x47, (try l.next()).?.other);
    const irq = (try l.next()).?.interrupts;
    try t.expect(irq.edge and irq.low and irq.count() == 2 and irq.line(0) == 33 and irq.line(1) == 34);
    try t.expectEqual(0x86, (try l.next()).?.other);
    const pins = (try l.next()).?.gpio_int;
    try t.expect(pins.edge and pins.polarity == .both and pins.count() == 1 and pins.pin(0) == 5);
    try t.expectEqual(0x8C, (try l.next()).?.other);
    try t.expectEqual(0x8E, (try l.next()).?.other);
    const bus = (try l.next()).?.i2c;
    try t.expect(bus.ten_bit and bus.device_initiated and bus.address == 0x211 and bus.speed == 1_000_000);
    try t.expectEqualStrings("\\_SB.I2C1", bus.controller);
    try t.expectEqual(null, try l.next());

    // Cut anywhere it ends in an error, and with any byte changed it ends.
    for (0..bytes.len - 2) |n| {
        var cut: List = .{ .bytes = bytes[0..n] };
        while (cut.next()) |r| try t.expect(r != null) else |e| try t.expectEqual(error.BadResource, e);
    }
    const copy = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(copy);
    for (copy, 0..) |old, k| {
        for (0..256) |x| {
            copy[k] = @intCast(x);
            var odd: List = .{ .bytes = copy };
            while (odd.next() catch null) |r| switch (r) {
                .gpio_int => |p| for (0..p.count()) |n| std.mem.doNotOptimizeAway(p.pin(n)),
                .interrupts => |p| for (0..p.count()) |n| std.mem.doNotOptimizeAway(p.line(n)),
                else => {},
            };
        }
        copy[k] = old;
    }
}
