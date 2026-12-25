//! Creating a database, cut short at every point, and files that are none of ours. A creation
//! cut short must open as an empty database; any other file must be refused and stay as it is.

const std = @import("std");
const Db = @import("db.zig").Db;
const MemStorage = @import("storage.zig").MemStorage;
const sim = @import("sim.zig");
const file = @import("file.zig");
const page = @import("page.zig");
const tmpPath = @import("db_test.zig").tmpPath;
const T = std.testing;

/// The page `Db.initFresh` writes first, spelled out here on its own: if that ever changes,
/// files cut short by older versions would no longer be recognised, and this turns red.
fn firstPage() page.Page {
    var p: page.Page = @splat(0);
    p[4] = @backingInt(page.Kind.meta);
    p[16] = 1; // txn 1; pgno 0 stays zero
    p[32..40].* = "ZIGDBv1\x00".*;
    p[40] = 1; // format version
    std.mem.writeInt(u32, p[44..48], 4096, .little);
    p[88] = 2; // page_count
    std.mem.writeInt(u32, p[0..4], @import("crc32c.zig").checksum(p[4..]), .little);
    return p;
}

fn memOf(bytes: []const u8) !MemStorage {
    var m = MemStorage.init(T.allocator);
    errdefer m.deinit();
    try m.bytes.appendSlice(T.allocator, bytes);
    return m;
}

/// Opens as an empty database that works from then on. Returns whether it was created anew.
fn recovers(bytes: []const u8) !bool {
    // Read-only, it is either the empty database or not one yet; nothing is written.
    var ro = try memOf(bytes);
    defer ro.deinit();
    if (Db.open(T.allocator, ro.storage(), .{ .read_only = true, .cache_pages = 1 })) |db| {
        try T.expectEqual(0, db.entryCount());
        db.close();
    } else |e| try T.expectEqual(error.ReadOnly, e);
    try T.expectEqualSlices(u8, bytes, ro.bytes.items);

    var m = try memOf(bytes);
    defer m.deinit();
    var created = false;
    {
        const db = try Db.open(T.allocator, m.storage(), .{ .cache_pages = 1 });
        defer db.close();
        created = db.recovery.created;
        try T.expectEqual(0, db.entryCount());
        var w = try db.beginWrite();
        try w.put("k", "v");
        try w.commit();
    }
    const db = try Db.open(T.allocator, m.storage(), .{ .cache_pages = 1 });
    defer db.close();
    var r = try db.beginRead();
    defer r.end();
    try T.expectEqualStrings("v", (try r.get("k")).?);
    return created;
}

fn refused(bytes: []const u8) !void {
    for ([_]bool{ false, true }) |read_only| {
        var m = try memOf(bytes);
        defer m.deinit();
        const r = Db.open(T.allocator, m.storage(), .{ .read_only = read_only, .cache_pages = 1 });
        if (r) |db| {
            db.close();
            std.debug.print("a foreign file of {d} bytes was taken for a database\n", .{bytes.len});
            return error.ForeignFileTaken;
        } else |e| try T.expectEqual(error.NotADatabase, e);
        try T.expectEqualSlices(u8, bytes, m.bytes.items);
        try T.expectEqual(0, m.syncs);
    }
}

test "creation: the first page is the one every version wrote" {
    var p: page.Page = undefined;
    page.writeMeta(&p, 0, .{ .txn = 1 });
    try T.expectEqualSlices(u8, &firstPage(), &p);
}

test "creation: every torn or short first page recovers" {
    const whole = firstPage();
    // Only the first 512-byte sector has bytes other than zero, so losing any set of whole
    // sectors is one of these states too: cut at 0, or not at all.
    try T.expect(std.mem.allEqual(u8, whole[512..], 0));
    var anew: usize = 0;
    for (0..page.size + 1) |cut| {
        // Every cut among the bytes that matter, then a sample.
        if (cut > 130 and cut % 509 != 0 and cut % 512 != 0) continue;
        var p: page.Page = @splat(0);
        @memcpy(p[0..cut], whole[0..cut]);
        // The file may end right there, or anywhere up to the page's end.
        for ([_]usize{ cut, cut + 1, 512, 513, 2048, page.size - 1, page.size }) |len| {
            if (len < cut or len > page.size) continue;
            anew += @intFromBool(try recovers(p[0..len]));
        }
    }
    try T.expect(anew > 500);
}

test "creation: page 0 durable, page 1 torn anywhere" {
    var second: page.Page = undefined;
    page.writeMeta(&second, 1, .{ .txn = 2 });
    var bytes: [2 * page.size]u8 = undefined;
    for (0..page.size + 1) |cut| {
        if (cut > 130 and cut % 509 != 0 and cut % 512 != 0) continue;
        @memset(&bytes, 0);
        bytes[0..page.size].* = firstPage();
        @memcpy(bytes[page.size..][0..cut], second[0..cut]);
        for ([_]usize{ cut, 512, page.size }) |len| {
            if (len < cut) continue;
            try T.expect(!try recovers(bytes[0 .. page.size + len]));
        }
    }
}

test "creation: power lost at every write and sync, and again while recovering" {
    // Open for the first time: write page 0, sync, write page 1, sync.
    const calls = 4;
    var states: usize = 0;
    var torn: usize = 0;
    for (0..400) |seed| for (1..calls + 1) |n| for ([_]sim.CrashStyle{ .drop_all, .keep_all, .random }) |style| {
        var image: []u8 = try T.allocator.alloc(u8, 0);
        defer T.allocator.free(image);
        // Cut the creation, then cut the open that finds it, then let one through.
        for (0..2) |round| {
            var dev = try sim.SimBlockDevice.initFromImage(T.allocator, seed * 100 + n * 10 + round, image);
            defer dev.deinit();
            dev.armPowerLoss(if (round == 0) n else 1 + (seed + n) % calls);
            if (Db.open(T.allocator, dev.storage(), .{ .cache_pages = 1 })) |db| db.close() else |e| try T.expectEqual(error.Io, e);
            const next = try dev.crashImage(style);
            T.allocator.free(image);
            image = next;
            if (image.len > 0 and image.len <= page.size and page.readMeta(image[0..page.size], 0) == null) torn += 1;
        }
        _ = try recovers(image);
        states += 1;
    };
    try T.expectEqual(400 * calls * 3, states);
    // The simulator did leave first pages that are not valid.
    // Few tears fall among the first page's 100 bytes that matter; the test above has them all.
    try T.expect(torn >= 20);
}

test "creation: foreign files of 1 to 8192 bytes are refused and untouched" {
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const whole = firstPage();
    var buf: [2 * page.size]u8 = undefined;
    for (1..buf.len + 1) |n| {
        // Every size up to a sector and around the page ends, a sample between.
        const edge = n <= 520 or (n > 4000 and n < 4200) or n > 8100;
        if (!edge and n % 37 != 0) continue;
        const b = buf[0..n];
        // Text.
        for (b, 0..) |*c, i| c.* = "shopping: eggs, milk\n"[i % 21];
        try refused(b);
        // Noise, which must not begin like our checksum by chance.
        rnd.bytes(b);
        b[0] = whole[0] +% 1;
        try refused(b);
        // Zeros but for the last byte.
        @memset(b, 0);
        b[n - 1] = if (n == 1) whole[0] +% 1 else 'x';
        if (n > 1) try refused(b);
        // Zeros alone are a creation cut short, up to one page; past it they are not.
        if (n > page.size) {
            @memset(b, 0);
            try refused(b);
        }
        // Begins exactly like our first page, then goes on differently.
        @memset(b, 0);
        const like = @min(n - 1, 1 + rnd.uintLessThan(usize, 120));
        @memcpy(b[0..like], whole[0..like]);
        b[like] = whole[like] +% 1 +| 1;
        if (b[like] != 0 and b[like] != whole[like]) try refused(b);
    }
}

test "creation: one wrong byte in a creation cut short makes it foreign" {
    const whole = firstPage();
    for ([_]usize{ 0, 1, 4, 33, 47, 89, 512, page.size }) |cut| for (0..page.size) |at| {
        if (at > 130 and at % 61 != 0) continue;
        var p: page.Page = @splat(0);
        @memcpy(p[0..cut], whole[0..cut]);
        p[at] ^= 0x40;
        // Flipping a byte cannot give another cut: those differ from `whole` only by zeros.
        try refused(&p);
    };
}

test "creation: small damaged databases are refused, not started over" {
    // Both metapages of an empty two-page database lost a bit.
    var bytes: [2 * page.size]u8 = undefined;
    bytes[0..page.size].* = firstPage();
    page.writeMeta(bytes[page.size..], 1, .{ .txn = 2 });
    bytes[50] ^= 1;
    bytes[page.size + 50] ^= 1;
    try refused(&bytes);
}

test "creation: openPath leaves foreign files alone in every mode" {
    var pb: [512]u8 = undefined;
    const path = try tmpPath(&pb, "foreign");
    defer {
        var lb: [600]u8 = undefined;
        file.unlink(std.fmt.bufPrint(&lb, "{s}-lock", .{path}) catch unreachable) catch {};
        file.unlink(path) catch {};
    }
    var text: [8192]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = "not a database. "[i % 16];
    for ([_]usize{ 1, 9, 511, 4096, 4097, 8192 }) |n| {
        var fs = try file.FileStorage.open(path, .fsync);
        defer fs.close();
        try fs.storage().truncate(0);
        try fs.storage().write(text[0..n], 0);
        for ([_]@import("db.zig").Access{ .shared, .exclusive, .unlocked }) |access| for ([_]bool{ false, true }) |ro| {
            try T.expectError(error.NotADatabase, Db.openPath(T.allocator, path, .{ .access = access, .read_only = ro, .sync = .fsync, .cache_pages = 1 }));
            var back: [8193]u8 = undefined;
            try T.expectEqual(n, try fs.storage().size());
            try fs.storage().read(&back, 0);
            try T.expectEqualSlices(u8, text[0..n], back[0..n]);
        };
    }
    // Emptied, the same file becomes a database; read-only it does not.
    var fs = try file.FileStorage.open(path, .fsync);
    defer fs.close();
    try fs.storage().truncate(0);
    try T.expectError(error.ReadOnly, Db.openPath(T.allocator, path, .{ .read_only = true, .cache_pages = 1 }));
    try T.expectEqual(0, try fs.storage().size());
    const db = try Db.openPath(T.allocator, path, .{ .sync = .fsync, .cache_pages = 1 });
    defer db.close();
    try T.expect(db.recovery.created);
}
