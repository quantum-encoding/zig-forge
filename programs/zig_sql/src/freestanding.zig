//! Compiled for freestanding targets by `zig build freestanding`: the engine over a storage
//! the caller supplies must not need an operating system, libc or a clock.

const std = @import("std");
const sql = @import("zig_sql");

export fn zig_sql_smoke(storage: *const sql.zig_db.Storage, memory: [*]u8, len: usize) c_int {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..len]);
    const a = fixed.allocator();
    const db = sql.zig_db.Db.open(a, storage.*, .{}) catch return 1;
    defer db.close();
    const c = sql.Connection.init(a, db, .{}) catch return 1;
    defer c.close();
    c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b); INSERT INTO t(b) VALUES('x'); SELECT * FROM t ORDER BY b") catch return 1;
    return 0;
}

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    while (true) {}
}
