//! Compiled for no operating system: the library asks for an allocator and a Storage, nothing else.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");

export fn zig_search_check(memory: [*]u8, len: usize, storage: *const zdb.Storage) i32 {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..len]);
    return run(fixed.allocator(), storage.*) catch -1;
}

fn run(gpa: std.mem.Allocator, storage: zdb.Storage) !i32 {
    const db = try zdb.Db.open(gpa, storage, .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{});
    var w = try zs.Writer.init(ix, &txn, gpa, .{});
    defer w.deinit();
    _ = try w.put("key", &.{"text"});
    _ = try w.delete("key");
    try w.finish();
    _ = try zs.check(&ix, &txn, gpa);
    var hits: [4]zs.Hit = undefined;
    return @intCast(try zs.find(&ix, &txn, gpa, "text", .{}, &hits));
}
