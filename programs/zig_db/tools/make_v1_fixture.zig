//! Writes src/testdata/v1.zdb. Build it against the zig_db of version 0.1.0 (commit
//! 83163f65), so the fixture is what that version really wrote:
//!   zig run --dep zig_db -Mroot=tools/make_v1_fixture.zig --dep zig_db_options \
//!     -Mzig_db=<0.1.0>/src/root.zig -Mzig_db_options=<file with: pub const mutation: []const u8 = "none";> \
//!     -lc -- <output>
//! `-- <file> check` instead reads a file a newer version changed.

const std = @import("std");
const zdb = @import("zig_db");

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const db = try zdb.Db.openPath(init.gpa, argv[1], .{ .sync = .fsync });
    defer db.close();
    var kb: [16]u8 = undefined;
    if (argv.len > 2) {
        var r = try db.beginRead();
        defer r.end();
        var c = r.cursor();
        defer c.deinit();
        var n: u32 = 0;
        var e = try c.first();
        while (e) |_| : (e = try c.next()) n += 1;
        std.debug.print("{d} user keys; vector index: ", .{n});
        if (zdb.vector.Index.open(&r, "emb")) |ix| std.debug.print("{s}\n", .{if (ix == null) "absent" else "opens"}) else |err| std.debug.print("{t}\n", .{err});
        return;
    }
    var vb: [100]u8 = undefined;
    var w = try db.beginWrite();
    for (0..400) |i| {
        @memset(&vb, @truncate(i));
        try w.put(try std.fmt.bufPrint(&kb, "key{d:0>4}", .{i}), vb[0 .. 20 + i % 50]);
    }
    var big: [9000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 7);
    try w.put("big", &big);
    const ix = try zdb.vector.Index.create(&w, "emb", 4, .f32);
    try ix.add(&w, 1, &.{ 1, 0, 0, 0 });
    try ix.add(&w, 2, &.{ 0, 1, 0, 0 });
    try ix.add(&w, 3, &.{ 0, 0.5, 0.5, 0 });
    const notes = try zdb.text.Index.init("notes");
    try notes.add(&w, 7, "a zebra crossing");
    try notes.add(&w, 8, "a road");
    try w.commit();
    // Leaves a freelist behind.
    w = try db.beginWrite();
    for (0..400) |i| if (i % 3 == 0) {
        _ = try w.delete(try std.fmt.bufPrint(&kb, "key{d:0>4}", .{i}));
    };
    try w.commit();
}
