//! Files written by version 0.1.0 keep opening. The fixture is the output of that version's
//! own code (tools/make_v1_fixture.zig built against commit 83163f65), not of this one.

const std = @import("std");
const Db = @import("db.zig").Db;
const vector = @import("vector.zig");
const text = @import("text.zig");
const MemStorage = @import("storage.zig").MemStorage;

const fixture = @embedFile("testdata/v1.zdb");

fn check(db: *Db) !void {
    var r = try db.beginRead();
    defer r.end();
    var kb: [16]u8 = undefined;
    for (0..400) |i| {
        const v = try r.get(try std.fmt.bufPrint(&kb, "key{d:0>4}", .{i}));
        if (i % 3 == 0) {
            try std.testing.expect(v == null);
        } else {
            try std.testing.expectEqual(20 + i % 50, v.?.len);
            for (v.?) |b| try std.testing.expectEqual(@as(u8, @truncate(i)), b);
        }
    }
    const big = (try r.get("big")).?;
    try std.testing.expectEqual(@as(usize, 9000), big.len);
    for (big, 0..) |b, i| try std.testing.expectEqual(@as(u8, @truncate(i *% 7)), b);
    const ix = (try vector.Index.open(&r, "emb")).?;
    var hits: [2]vector.Hit = undefined;
    try std.testing.expectEqual(@as(usize, 2), try ix.search(&r, &.{ 0, 1, 0, 0 }, .cosine, &hits));
    try std.testing.expectEqual(@as(u64, 2), hits[0].id);
    const notes = try text.Index.init("notes");
    var th: [2]text.Hit = undefined;
    try std.testing.expectEqual(@as(usize, 1), try notes.search(&r, "zebra", &th));
    try std.testing.expectEqual(@as(u64, 7), th[0].id);
}

test "compat: a version 0.1.0 file opens, reads, takes writes, shrinks and gains a graph" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    try mem.storage().write(fixture, 0);
    {
        const db = try Db.open(a, mem.storage(), .{ .read_only = true });
        defer db.close();
        try std.testing.expect(!db.recovery.created and !db.recovery.fell_back);
        try check(db);
    }
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var w = try db.beginWrite();
    try w.put("new", "value");
    const ix = (try vector.Index.open(&w, "emb")).?;
    try ix.enableAnn(&w, .{});
    try w.commit();
    _ = try db.compact(.{});
    try check(db);
    var r = try db.beginRead();
    defer r.end();
    var hits: [1]vector.Hit = undefined;
    try std.testing.expectEqual(@as(usize, 1), try ix.searchAnn(&r, &.{ 0, 1, 0, 0 }, 10, &hits));
    try std.testing.expectEqual(@as(u64, 2), hits[0].id);
}
