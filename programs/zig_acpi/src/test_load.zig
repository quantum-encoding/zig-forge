//! Tables, and the names that they make.
const std = @import("std");
const acpi = @import("root.zig");
const t = std.testing;
const Name = acpi.code.Name;

/// A table around `code`, with the right length and checksum.
pub fn wrap(comptime signature: *const [4]u8, comptime revision: u8, comptime code: []const u8) [36 + code.len]u8 {
    var b: [36 + code.len]u8 = @splat(0);
    @setEvalBranchQuota(100_000);
    b[0..4].* = signature.*;
    std.mem.writeInt(u32, b[4..8], b.len, .little);
    b[8] = revision;
    @memcpy(b[36..], code);
    seal(&b);
    return b;
}
pub fn seal(b: []u8) void {
    b[9] = 0;
    var sum: u8 = 0;
    for (b) |x| sum +%= x;
    b[9] = 0 -% sum;
}
/// `n` times the byte.
pub fn many(comptime byte: u8, comptime n: usize) []const u8 {
    const b: [n]u8 = @splat(byte);
    return &b;
}
fn start() !acpi.Interpreter {
    return .init(t.allocator, .{}, .{});
}
fn get(i: *acpi.Interpreter, comptime path: []const u8) !*acpi.namespace.Node {
    return i.space.find(i.space.root, .{ .from_root = true, .segments = path });
}
fn integer(i: *acpi.Interpreter, comptime path: []const u8) !u64 {
    return (try get(i, path)).object.data.integer;
}

test "a table is taken whole or refused" {
    const good = wrap("DSDT", 2, "\x08AAAA\x01");
    var i = try start();
    defer i.deinit();
    var b = good;
    b[40] ^= 1;
    try t.expectError(error.BadChecksum, i.load(&b, .nothing));
    b = good;
    b[0] = 'X';
    seal(&b);
    try t.expectError(error.NotBytecode, i.load(&b, .nothing));
    b = good;
    b[4] = 35;
    seal(&b);
    try t.expectError(error.BadLength, i.load(&b, .nothing));
    b = good;
    b[4] += 1;
    seal(&b);
    try t.expectError(error.Truncated, i.load(&b, .nothing));
    try t.expectError(error.Truncated, i.load(good[0..35], .nothing));
    try t.expectError(error.Truncated, i.load("", .nothing));
    try t.expectError(error.NotFound, get(&i, "AAAA"));
    // What lies behind the table is not its own.
    try i.load(&(good ++ [_]u8{ 0xEE, 0xEE, 0xEE }), .nothing);
    try t.expectEqual(1, try integer(&i, "AAAA"));
    try t.expectEqual(0, i.problem_count);
}

test "every kind of object" {
    var i = try start();
    defer i.deinit();
    try i.load(@embedFile("kinds"), .nothing);
    try t.expectEqual(0, i.problem_count);
    try t.expectEqual(0x1234, try integer(&i, "NUM_"));
    try t.expectEqual(0x123456789ABCDEF0, try integer(&i, "BIG_"));
    try t.expectEqualStrings("text", (try get(&i, "STR_")).object.data.string.data);
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 0, 0, 0 }, (try get(&i, "BUF_")).object.data.buffer.data);
    const p = (try get(&i, "PKG_")).object.data.package.items;
    try t.expectEqual(4, p.len);
    try t.expectEqual(1, p[0].integer);
    try t.expectEqualStrings("a", p[1].string.data);
    try t.expectEqualStrings("_SB_", p[2].name.name.segments);
    try t.expectEqual(2, p[3].package.items[0].integer);
    const long = (try get(&i, "PKV_")).object.data.package.items;
    try t.expectEqual(0x1234, long.len);
    try t.expectEqual(.none, std.meta.activeTag(long[1]));
    try t.expectEqual(try get(&i, "NUM_"), (try get(&i, "ALN_")).real());
    try t.expectEqual(3, (try get(&i, "MTX_")).object.mutex.level);
    const m = (try get(&i, "MTH_")).object.method;
    try t.expectEqual(2, m.arguments);
    try t.expect(m.serialized);
    try t.expectEqual(5, m.code.len);
    try t.expectEqual(acpi.namespace.Region{ .space = 0, .address = 0x1000, .length = 0x20 }, (try get(&i, "REG_")).object.region);
    const w = (try get(&i, "WRD_")).object.field;
    try t.expectEqual(40, w.at);
    try t.expectEqual(16, w.len);
    try t.expectEqual(2, w.access.width);
    const x = (try get(&i, "IXB_")).object.field;
    try t.expectEqual(3, x.at);
    try t.expectEqual(1, x.access.update);
    try t.expectEqual(try get(&i, "DAT_"), x.in.index.data);
    const k = (try get(&i, "BKA_")).object.field;
    try t.expectEqual(2, k.in.bank.value);
    try t.expect(k.access.lock);
    try t.expectEqual(2, k.access.update);
    try t.expectEqual(0x410, (try get(&i, "CPU0")).object.processor.address);
    try t.expectEqual(2, (try get(&i, "PWR_")).object.power.order);
    try t.expectEqual(5, try integer(&i, "_SB_DEV0LATE"));
    // The branch that is not taken makes nothing.
    try t.expectEqual(1, try integer(&i, "YES0"));
    try t.expectEqual(1, try integer(&i, "YES1"));
    try t.expectError(error.NotFound, get(&i, "NO00"));
    try t.expectError(error.NotFound, get(&i, "NO01"));
}

test "QEMU's tables load without a word" {
    const S5 = "_S5_";
    inline for (.{ "qemu-q35-dsdt", "qemu-pc-dsdt" }) |name| {
        var i = try start();
        defer i.deinit();
        try i.load(@embedFile(name), .nothing);
        try t.expectEqual(0, i.problem_count);
        try t.expectEqual(4, (try get(&i, S5)).object.data.package.items.len);
        try t.expect((try get(&i, "_SB_PCI0")).object == .device);
    }
    var i = try start();
    defer i.deinit();
    try i.load(@embedFile("qemu-virt-dsdt"), .nothing);
    try i.load(@embedFile("qemu-virt-ssdt"), .nothing);
    try t.expectEqual(0, i.problem_count);
}

test "numbers have 32 bits when the first table is of revision 1" {
    inline for (.{ .{ 1, 0xFFFFFFFF }, .{ 2, 0xFFFFFFFFFFFFFFFF } }) |c| {
        var i = try start();
        defer i.deinit();
        try i.load(&wrap("DSDT", c[0], "\x08AAAA\xFF"), .nothing);
        // Another table does not change it.
        try i.load(&wrap("SSDT", 3 - c[0], "\x08BBBB\x74\x00\x01\x00"), .nothing);
        try t.expectEqual(c[1], try integer(&i, "AAAA"));
        try t.expectEqual(c[1], try integer(&i, "BBBB"));
    }
}

test "an SSDT does not say how wide numbers are" {
    var i = try start();
    defer i.deinit();
    try i.load(&wrap("SSDT", 1, "\x08AAAA\xFF"), .nothing);
    try t.expectEqual(0xFFFFFFFFFFFFFFFF, try integer(&i, "AAAA"));
}

test "a part of a buffer keeps inside it" {
    const buffer = "\x08BUF0\x11\x03\x0A\x04";
    inline for (.{
        // CreateDWordField (BUF0, 0, PART), and at 1; the last bit, and one more.
        .{ "\x8ABUF0\x00PART", 0, 32 },
        .{ "\x8ABUF0\x01PART", null, 0 },
        .{ "\x8DBUF0\x0A\x1FPART", 31, 1 },
        .{ "\x8DBUF0\x0A\x20PART", null, 0 },
        .{ "\x8BBUF0\x0A\x02PART", 16, 16 },
        .{ "\x8CBUF0\xFFPART", null, 0 },
        .{ "\x8FBUF0\x00PART", null, 0 },
        .{ "\x5B\x13BUF0\x0A\x05\x0A\x1BPART", 5, 27 },
        .{ "\x5B\x13BUF0\x0A\x05\x0A\x1CPART", null, 0 },
        .{ "\x5B\x13BUF0\x0A\x05\x00PART", null, 0 },
    }) |c| {
        var i = try start();
        defer i.deinit();
        try i.load(&wrap("DSDT", 2, buffer ++ c[0]), .nothing);
        if (@as(?u64, c[1])) |at| {
            const f = (try get(&i, "PART")).object.field;
            try t.expectEqual(at, f.at);
            try t.expectEqual(c[2], f.len);
            try t.expectEqual((try get(&i, "BUF0")).object.data.buffer, f.in.buffer);
        } else {
            try t.expectError(error.NotFound, get(&i, "PART"));
            try t.expectEqual(error.OutOfRange, i.problems[0].why);
        }
    }
}

test "a broken term is left out and the rest stays" {
    var j = try start();
    defer j.deinit();
    try j.load(&wrap("DSDT", 2, "\x08AAAA\x01" ++ "\x10\x0BXXXX\x08IN00\x01" ++ "\x5B\x82\x0CDEV0\x02\x08LOST\x01" ++ "\x08AAAA\x00" ++ "\x08BBBB\x01"), .nothing);
    try t.expectEqual(3, j.problem_count);
    try t.expectEqual(error.NotFound, j.problems[0].why);
    try t.expectEqual(error.BadOperator, j.problems[1].why);
    try t.expectEqual(error.Exists, j.problems[2].why);
    try t.expectEqual(1, try integer(&j, "AAAA"));
    try t.expectEqual(1, try integer(&j, "BBBB"));
    try t.expect((try get(&j, "DEV0")).object == .device);
    try t.expectError(error.NotFound, get(&j, "IN00"));
    try t.expectError(error.NotFound, get(&j, "DEV0LOST"));

    // An If whose condition is broken: its length is known, so what comes after it is too.
    var k = try start();
    defer k.deinit();
    try k.load(&wrap("DSDT", 2, "\xA0\x04\x5B\xFF\x01" ++ "\x08BBBB\x01"), .nothing);
    try t.expectEqual(1, k.problem_count);
    try t.expectEqual(1, try integer(&k, "BBBB"));
}

test "a plain name is looked for upwards, one with a path is not" {
    var i = try start();
    defer i.deinit();
    try i.load(&wrap("DSDT", 2, "\x08AAAA\x0A\x07" ++ "\x5B\x82\x18DEV0" ++ "\x08BBBB" ++ "AAAA" ++ "\x08CCCC" ++ "^AAAA"), .nothing);
    try t.expectEqual(7, try integer(&i, "DEV0BBBB"));
    try t.expectEqual(7, try integer(&i, "DEV0CCCC"));
    try t.expectError(error.NotFound, i.space.find(try get(&i, "DEV0"), .{ .up = 1, .segments = "BBBB" }));
    try t.expectError(error.NotFound, i.space.find(i.space.root, .{ .up = 1, .segments = "AAAA" }));
    try t.expectError(error.NotFound, i.space.find(try get(&i, "DEV0"), .{ .segments = "DEV0AAAA" }));
}
