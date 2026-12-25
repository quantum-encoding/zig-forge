//! The sector layer over devices with other sector sizes, as a kernel would stack it.
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

test "a cryptsetup volume through a 512-, 1024- and 4096-byte block device" {
    const image = try support.unpack(support.fixture_argon2);
    defer gpa.free(image);
    var want: [support.data_size]u8 = undefined;
    support.plaintext(&want);
    for ([_]u32{ 512, 1024, 4096 }) |ss| {
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var bottom: luks.StorageDevice = .{ .storage = memory.storage() };
        const disk = try bottom.device(ss);
        // Header and data both go through the block device, never around it.
        var bytes: luks.DeviceStorage = .{ .lower = disk };
        var v = try luks.Volume.open(.{ .gpa = gpa }, bytes.storage());
        defer v.deinit();
        var key: luks.SecretKey = .{};
        defer key.wipe();
        _ = try v.unlock(support.passphrase, null, &key);
        var scratch: [4096]u8 = undefined; // one sector: the write path has to loop
        var crypt = try luks.CryptDevice.init(disk, try v.layout(), key.slice(), &scratch);
        const dev = crypt.device();
        var got: [support.data_size]u8 = undefined;
        try dev.read(0, &got);
        try testing.expectEqualSlices(u8, &want, &got);
        const theirs = try gpa.dupe(u8, image);
        defer gpa.free(theirs);
        @memset(image[support.data_offset..], 0);
        try dev.write(0, &want);
        try dev.flush();
        try testing.expectEqualSlices(u8, theirs, image);
        // The plaintext handed to write() is const and stays; the scratch and key schedule go.
        crypt.deinit();
        try testing.expect(std.mem.allEqual(u8, &scratch, 0));
    }
}

test "iv_tweak: a segment that starts in the middle of cryptsetup's numbering" {
    const image = try support.unpack(support.fixture_argon2);
    defer gpa.free(image);
    var want: [support.data_size]u8 = undefined;
    support.plaintext(&want);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(.{ .gpa = gpa }, memory.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = try v.unlock(support.passphrase, null, &key);
    // Sector 1 of the volume, described as sector 0 of a segment numbered from 4096 / 512 = 8.
    var layout = try v.layout();
    layout.offset += 4096;
    layout.iv_tweak = 8;
    var bottom: luks.StorageDevice = .{ .storage = memory.storage() };
    var scratch: [4096]u8 = undefined;
    var crypt = try luks.CryptDevice.init(try bottom.device(512), layout, key.slice(), &scratch);
    defer crypt.deinit();
    var got: [support.data_size - 4096]u8 = undefined;
    try crypt.device().read(0, &got);
    try testing.expectEqualSlices(u8, want[4096..], &got);
}

test "layouts that do not fit the device below are refused" {
    var bytes: [16384]u8 = @splat(0);
    var memory: luks.MemoryStorage = .{ .bytes = &bytes };
    var bottom: luks.StorageDevice = .{ .storage = memory.storage() };
    const d512 = try bottom.device(512);
    const d4096 = try bottom.device(4096);
    const key: [64]u8 = @splat(5);
    var scratch: [4096]u8 = undefined;
    const base: luks.Layout = .{ .offset = 8192, .size = null, .iv_tweak = 0, .sector_size = 4096 };
    const init = luks.CryptDevice.init;
    try testing.expectEqual(@as(u64, 2), (try init(d512, base, &key, &scratch)).sector_count);
    var l = base;
    l.sector_size = 512; // would need read-modify-write below: a torn write could hit neighbours
    try testing.expectError(error.UnsupportedSectorSize, init(d4096, l, &key, &scratch));
    l = base;
    l.offset = 8192 + 512;
    try testing.expectError(error.UnsupportedSectorSize, init(d4096, l, &key, &scratch));
    for ([_]u64{ 16384, 1 << 40, std.math.maxInt(u64) - 511 }) |offset| {
        l = base;
        l.offset = offset;
        try testing.expectError(error.DataOutOfRange, init(d512, l, &key, &scratch));
    }
    l = base;
    l.size = 12288;
    try testing.expectError(error.DataOutOfRange, init(d512, l, &key, &scratch));
    l.size = std.math.maxInt(u64) - 4095;
    try testing.expectError(error.DataOutOfRange, init(d512, l, &key, &scratch));
    try testing.expectError(error.ScratchTooSmall, init(d512, base, &key, scratch[0..4095]));
    try testing.expectError(error.UnsupportedKeySize, init(d512, base, key[0..48], &scratch));
}

test "DeviceStorage: byte ranges across 4096-byte sectors leave their neighbours alone" {
    var bytes: [16384]u8 = @splat('.');
    var memory: luks.MemoryStorage = .{ .bytes = &bytes };
    var bottom: luks.StorageDevice = .{ .storage = memory.storage() };
    var d: luks.DeviceStorage = .{ .lower = try bottom.device(4096) };
    const s = d.storage();
    try testing.expectEqual(@as(u64, 16384), try s.size());
    const ranges = [_][2]usize{ .{ 512, 512 }, .{ 3584, 1024 }, .{ 512, 12288 }, .{ 4096, 8192 }, .{ 15872, 512 } };
    for (ranges) |r| {
        @memset(&bytes, '.');
        const text: [16384]u8 = @splat('x');
        try s.write(r[0], text[0..r[1]]);
        for (bytes, 0..) |c, i| try testing.expectEqual(@as(u8, if (i >= r[0] and i < r[0] + r[1]) 'x' else '.'), c);
        var back: [16384]u8 = undefined;
        try s.read(r[0], back[0..r[1]]);
        try testing.expect(std.mem.allEqual(u8, back[0..r[1]], 'x'));
    }
    var one: [1024]u8 = undefined;
    try testing.expectError(error.EndOfStorage, s.read(15872, &one));
    try testing.expectError(error.EndOfStorage, s.write(std.math.maxInt(u64), &one));
}
