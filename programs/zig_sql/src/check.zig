//! PRAGMA integrity_check: every row decodes, every index holds exactly its table's rows,
//! and NOT NULL and uniqueness hold. (zig_db itself checksums every page it reads.)

const std = @import("std");
const codec = @import("codec.zig");
const common = @import("common.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");
const dml = @import("dml.zig");
const ev = @import("eval.zig");
const zdb = @import("zig_db");
const Error = common.Error;

/// Descriptions of what is wrong, at most 100; empty when all is well.
pub fn database(env: *ev.Env) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var none: dml.Suspects = .{ .a = env.gpa };
    var w = try dml.Writer.init(env, false, &none);
    defer w.deinit();
    const c = try store.Cursor.create(env.gpa);
    defer c.destroy(env.gpa);
    for (env.sch.entries) |e| {
        const o = env.sch.find(e.name) orelse continue;
        if (o != .table) continue;
        const t = o.table;
        var rows: u64 = 0;
        const prefix = store.tablePrefix(t.id);
        var at = try c.seek(env.tx, &prefix);
        while (at) |kv| : (at = try c.next()) {
            if (!std.mem.startsWith(u8, kv.key, &prefix)) break;
            if (out.items.len >= 100) return out.items;
            try env.tick();
            if (kv.key.len != store.row_key_len) {
                try note(env, &out, "table {s} has a malformed key", .{t.name});
                continue;
            }
            rows += 1;
            w.tmp.reset();
            const id = codec.readOrderedInt(kv.key[5..13]);
            const row = (w.readRow(t, id, w.tmp.allocator()) catch |err| switch (err) {
                error.Corrupt => null,
                else => return err,
            }) orelse {
                try note(env, &out, "row {d} of table {s} cannot be read", .{ id, t.name });
                continue;
            };
            for (t.cols, 0..) |col, i| if (col.not_null != null and row[i] == .null)
                try note(env, &out, "NULL value in {s}.{s}", .{ t.name, col.name });
            for (t.indexes) |ix| {
                var buf: [zdb.max_key]u8 = undefined;
                const key = try w.entryKey(&buf, ix, row);
                if (w.cut and !ix.long_keys) try note(env, &out, "index {s} lacks the mark for long keys", .{ix.name});
                if (try env.tx.get(key) == null)
                    try note(env, &out, "row {d} missing from index {s}", .{ id, ix.name });
                if (ix.unique and try w.hasDuplicate(ix, row)) try note(env, &out, "non-unique entry in index {s}", .{ix.name});
            }
        }
        // As many entries as rows, and each row's entry is there: so none is left over.
        for (t.indexes) |ix| {
            var entries: u64 = 0;
            const p = store.indexPrefix(ix.id);
            var i = try c.seek(env.tx, &p);
            while (i) |kv| : (i = try c.next()) {
                if (!std.mem.startsWith(u8, kv.key, &p)) break;
                try env.tick();
                entries += 1;
            }
            if (entries != rows) try note(env, &out, "wrong # of entries in index {s}", .{ix.name});
        }
    }
    return out.items;
}

fn note(env: *ev.Env, out: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) Error!void {
    try out.append(env.a, try std.fmt.allocPrint(env.a, fmt, args));
}
