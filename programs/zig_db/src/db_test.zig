//! Direct tests of the engine's behaviour (the fuzzer covers the random space).

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const MemStorage = @import("storage.zig").MemStorage;

test "db: put, get, delete, commit and reopen" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    {
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        try std.testing.expect(db.recovery.created);
        var w = try db.beginWrite();
        try w.put("alpha", "1");
        try w.put("beta", "2");
        try std.testing.expectEqualStrings("1", (try w.get("alpha")).?);
        try std.testing.expect(try w.delete("alpha"));
        try std.testing.expect(!try w.delete("alpha"));
        try w.commit();
    }
    {
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        try std.testing.expect(!db.recovery.created);
        var r = try db.beginRead();
        defer r.end();
        try std.testing.expect((try r.get("alpha")) == null);
        try std.testing.expectEqualStrings("2", (try r.get("beta")).?);
    }
}

test "db: thousands of keys split and merge, cursor walks both ways" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    const n = 5000;
    var kb: [16]u8 = undefined;
    {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{i}) catch unreachable;
            try w.put(k, k);
        }
        try w.commit();
    }
    {
        var r = try db.beginRead();
        defer r.end();
        var c = r.cursor();
        defer c.deinit();
        var count: u32 = 0;
        var e = try c.first();
        while (e) |kv| : (e = try c.next()) {
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{count}) catch unreachable;
            try std.testing.expectEqualStrings(k, kv.key);
            count += 1;
        }
        try std.testing.expectEqual(@as(u32, n), count);
        e = try c.last();
        while (e) |_| : (e = try c.prev()) count -= 1;
        try std.testing.expectEqual(@as(u32, 0), count);
    }
    {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i % 7 == 0) continue;
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{i}) catch unreachable;
            try std.testing.expect(try w.delete(k));
        }
        try w.commit();
    }
    var r = try db.beginRead();
    defer r.end();
    try std.testing.expectEqual(@as(u64, (n + 6) / 7), r.entries);
}
