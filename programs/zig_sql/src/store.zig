//! The bridge to zig_db: the key space, and transactions with an undo log on top of zig_db's
//! all-or-nothing ones, which is what statement rollback and savepoints are made of.
//!
//! Keys (SPEC.md): 'M' settings, 'C' catalog, 'T' table rows, 'I' index entries.

const std = @import("std");
const zdb = @import("zig_db");
const common = @import("common.zig");
const codec = @import("codec.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;

pub fn mapError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => error.Corrupt,
        error.NotADatabase => error.NotADatabase,
        error.NoSpace => error.NoSpace,
        error.ReadOnly => error.ReadOnly,
        error.WriterActive, error.Locked, error.TooManyReaders => error.Busy,
        error.ValueTooLarge, error.KeyTooLarge => error.TooBig,
        error.TxnClosed, error.TxnFailed, error.EmptyKey, error.Forked => error.Misuse,
        else => error.Io,
    };
}

pub const row_key_len = 13;
pub const IdPrefix = [5]u8;

fn idPrefix(space: u8, id: u32) IdPrefix {
    var k: IdPrefix = undefined;
    k[0] = space;
    std.mem.writeInt(u32, k[1..5], id, .big);
    return k;
}

pub fn tablePrefix(id: u32) IdPrefix {
    return idPrefix('T', id);
}
pub fn indexPrefix(id: u32) IdPrefix {
    return idPrefix('I', id);
}
pub fn catalogKey(id: u32) IdPrefix {
    return idPrefix('C', id);
}

pub fn rowKey(table: u32, rowid: i64) [row_key_len]u8 {
    return tablePrefix(table) ++ codec.orderedInt(rowid);
}

/// A setting that belongs to an object ('a': AUTOINCREMENT high mark, 'k': index holds cut keys).
pub fn objectSetting(what: u8, id: u32) [6]u8 {
    return .{ 'M', what } ++ idPrefix(0, id)[1..5].*;
}

pub const key_format = "Mf";
pub const key_cookie = "Mc";
pub const key_next_id = "Mn";
pub const format_text = "zig_sql format 1";

const Undo = struct {
    key: []u8,
    old: ?[]u8,

    fn free(u: Undo, a: Allocator) void {
        a.free(u.key);
        if (u.old) |o| a.free(o);
    }
};

/// One zig_db transaction, shared by the connection and the statements running in it.
pub const Tx = struct {
    a: Allocator,
    txn: zdb.Txn,
    writable: bool,
    /// The connection's hold plus one per running statement.
    refs: u32 = 1,
    /// What to restore, oldest first. Kept only while `logging`.
    undo: std.ArrayList(Undo) = .empty,
    undo_bytes: usize = 0,
    undo_limit: usize,
    logging: bool = false,

    pub fn beginRead(a: Allocator, db: *zdb.Db, limits: *const common.Limits) Error!*Tx {
        const tx = try a.create(Tx);
        errdefer a.destroy(tx);
        tx.* = .{ .a = a, .txn = db.beginRead() catch |e| return mapError(e), .writable = false, .undo_limit = limits.memory };
        return tx;
    }

    pub fn beginWrite(a: Allocator, db: *zdb.Db, limits: *const common.Limits, wait_ms: u32) Error!*Tx {
        const tx = try a.create(Tx);
        errdefer a.destroy(tx);
        const t = if (wait_ms == 0) db.beginWrite() else db.beginWriteWait(wait_ms);
        tx.* = .{ .a = a, .txn = t catch |e| return mapError(e), .writable = true, .undo_limit = limits.memory };
        return tx;
    }

    pub fn retain(tx: *Tx) *Tx {
        tx.refs += 1;
        return tx;
    }

    /// Drop one hold; the last one ends the transaction, discarding what was not committed.
    pub fn release(tx: *Tx) void {
        tx.refs -= 1;
        if (tx.refs > 0) return;
        tx.txn.end();
        tx.dropUndo(0);
        tx.undo.deinit(tx.a);
        tx.a.destroy(tx);
    }

    pub fn commit(tx: *Tx) Error!void {
        tx.txn.commit() catch |e| return mapError(e);
    }

    /// Valid until the next call on this transaction.
    pub fn get(tx: *Tx, key: []const u8) Error!?[]const u8 {
        return tx.txn.get(key) catch |e| return mapError(e);
    }

    pub fn put(tx: *Tx, key: []const u8, val: []const u8) Error!void {
        if (tx.logging) try tx.log(key);
        tx.txn.put(key, val) catch |e| return mapError(e);
    }

    pub fn delete(tx: *Tx, key: []const u8) Error!bool {
        if (tx.logging) try tx.log(key);
        return tx.txn.delete(key) catch |e| return mapError(e);
    }

    fn log(tx: *Tx, key: []const u8) Error!void {
        const old = try tx.get(key);
        const size = key.len + if (old) |o| o.len else 0;
        if (tx.undo_bytes + size > tx.undo_limit) return error.Limit;
        const saved = if (old) |o| try tx.a.dupe(u8, o) else null;
        errdefer if (saved) |s| tx.a.free(s);
        const own = try tx.a.dupe(u8, key);
        errdefer tx.a.free(own);
        try tx.undo.append(tx.a, .{ .key = own, .old = saved });
        tx.undo_bytes += size;
    }

    /// Undo every change made since the log had `mark` entries.
    pub fn rollbackTo(tx: *Tx, mark: usize) Error!void {
        while (tx.undo.items.len > mark) {
            const u = tx.undo.items[tx.undo.items.len - 1];
            if (u.old) |o| {
                tx.txn.put(u.key, o) catch |e| return mapError(e);
            } else {
                _ = tx.txn.delete(u.key) catch |e| return mapError(e);
            }
            tx.dropUndo(tx.undo.items.len - 1);
        }
    }

    /// Forget log entries from `mark` on: their changes can no longer be undone.
    pub fn dropUndo(tx: *Tx, mark: usize) void {
        while (tx.undo.items.len > mark) {
            const u = tx.undo.pop().?;
            tx.undo_bytes -= u.key.len + if (u.old) |o| o.len else 0;
            u.free(tx.a);
        }
    }

    /// The last key under `prefix`, copied to `buf`.
    pub fn lastKey(tx: *Tx, c: *Cursor, prefix: []const u8) Error!?[]const u8 {
        var bound: [zdb.max_key]u8 = undefined;
        @memcpy(bound[0..prefix.len], prefix);
        const n = codec.successor(bound[0..prefix.len]);
        const e = (try c.seekBefore(tx, bound[0..n])) orelse return null;
        return if (std.mem.startsWith(u8, e.key, prefix)) e.key else null;
    }

    pub fn getInt(tx: *Tx, key: []const u8) Error!?u64 {
        const v = (try tx.get(key)) orelse return null;
        if (v.len != 8) return error.Corrupt;
        return std.mem.readInt(u64, v[0..8], .big);
    }

    pub fn putInt(tx: *Tx, key: []const u8, v: u64) Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .big);
        try tx.put(key, &b);
    }

    /// Delete every key under `prefix`.
    pub fn deletePrefix(tx: *Tx, c: *Cursor, prefix: []const u8) Error!void {
        while (try c.seek(tx, prefix)) |e| {
            if (!std.mem.startsWith(u8, e.key, prefix)) return;
            var k: [zdb.max_key]u8 = undefined;
            @memcpy(k[0..e.key.len], e.key);
            _ = try tx.delete(k[0..e.key.len]);
        }
    }
};

/// A zig_db cursor that can be pointed at one transaction after another. Entries stay valid
/// until the cursor moves.
pub const Cursor = struct {
    c: ?zdb.Cursor = null,

    pub fn create(a: Allocator) Error!*Cursor {
        const c = try a.create(Cursor);
        c.c = null;
        return c;
    }

    pub fn destroy(c: *Cursor, a: Allocator) void {
        c.close();
        a.destroy(c);
    }

    /// Must run before the transaction it was used on ends.
    pub fn close(c: *Cursor) void {
        if (c.c) |*z| z.deinit();
        c.c = null;
    }

    fn on(c: *Cursor, tx: *Tx) *zdb.Cursor {
        if (c.c) |*z| {
            if (z.txn == &tx.txn) return z;
            z.deinit();
        }
        c.c = tx.txn.cursor();
        return &c.c.?;
    }

    pub fn seek(c: *Cursor, tx: *Tx, key: []const u8) Error!?zdb.Entry {
        return c.on(tx).seek(key) catch |e| return mapError(e);
    }

    /// The last entry whose key is below `key`.
    pub fn seekBefore(c: *Cursor, tx: *Tx, key: []const u8) Error!?zdb.Entry {
        const z = c.on(tx);
        const at = z.seek(key) catch |e| return mapError(e);
        return (if (at == null) z.last() else z.prev()) catch |e| return mapError(e);
    }

    pub fn next(c: *Cursor) Error!?zdb.Entry {
        return c.c.?.next() catch |e| return mapError(e);
    }

    pub fn prev(c: *Cursor) Error!?zdb.Entry {
        return c.c.?.prev() catch |e| return mapError(e);
    }
};
