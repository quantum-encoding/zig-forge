//! C ABI over the Zig API (include/zig_db.h documents ownership and lifetimes).
//! Every entry point validates its pointers and returns a code; none panics on bad input.

const std = @import("std");
const builtin = @import("builtin");
const zdb = @import("zig_db");

const gpa: std.mem.Allocator = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;

pub const OK: c_int = 0;
pub const NOTFOUND: c_int = 1;
pub const E_INVAL: c_int = -1;
pub const E_CORRUPT: c_int = -2;
pub const E_NOTDB: c_int = -3;
pub const E_IO: c_int = -4;
pub const E_NOSPACE: c_int = -5;
pub const E_NOMEM: c_int = -6;
pub const E_KEYSIZE: c_int = -7;
pub const E_VALSIZE: c_int = -8;
pub const E_READONLY: c_int = -9;
pub const E_BUSY: c_int = -10;
pub const E_READERS: c_int = -11;
pub const E_POISONED: c_int = -12;
pub const E_TXN: c_int = -13;
pub const E_NOINDEX: c_int = -14;
pub const E_MISMATCH: c_int = -15;
pub const E_ACCESS: c_int = -16;
pub const E_LOCKED: c_int = -17;
pub const E_NOLOCKS: c_int = -18;
pub const E_SESSION: c_int = -19;
pub const E_FORKED: c_int = -20;

const Db = struct { db: *zdb.Db };
const TxnBox = struct { txn: zdb.Txn };
const CursorBox = struct { cur: zdb.Cursor };

pub const Hit = extern struct { id: u64, score: f32 };

fn code(e: anyerror) c_int {
    return switch (e) {
        error.Corrupt => E_CORRUPT,
        error.NotADatabase => E_NOTDB,
        error.Io => E_IO,
        error.NoSpace => E_NOSPACE,
        error.OutOfMemory => E_NOMEM,
        error.KeyTooLarge, error.EmptyKey => E_KEYSIZE,
        error.ValueTooLarge => E_VALSIZE,
        error.ReadOnly => E_READONLY,
        error.WriterActive => E_BUSY,
        error.TooManyReaders => E_READERS,
        error.Poisoned => E_POISONED,
        error.TxnClosed, error.TxnFailed => E_TXN,
        error.NoAnnIndex => E_NOINDEX,
        error.IndexMismatch, error.DimensionMismatch => E_MISMATCH,
        error.FileNotFound, error.AccessDenied => E_ACCESS,
        error.Locked => E_LOCKED,
        error.LockingUnsupported => E_NOLOCKS,
        error.LockFileMismatch, error.SessionLost => E_SESSION,
        error.Forked => E_FORKED,
        else => E_INVAL,
    };
}

fn bytes(p: ?*const anyopaque, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    const ptr = p orelse return null;
    return @as([*]const u8, @ptrCast(ptr))[0..len];
}

export fn zdb_open(path: ?[*:0]const u8, flags: u32, out: ?*?*Db) c_int {
    const o = out orelse return E_INVAL;
    o.* = null;
    const p = path orelse return E_INVAL;
    if (flags & ~@as(u32, 1 | 2 | 4 | 8) != 0) return E_INVAL;
    const opts: zdb.Options = .{
        .read_only = flags & 1 != 0,
        .sync = if (flags & 2 != 0) .fsync else .full,
        .access = if (flags & 8 != 0) .unlocked else if (flags & 4 != 0) .exclusive else .shared,
    };
    const box = gpa.create(Db) catch return E_NOMEM;
    box.db = zdb.Db.openPath(gpa, std.mem.span(p), opts) catch |e| {
        gpa.destroy(box);
        return code(e);
    };
    o.* = box;
    return OK;
}

export fn zdb_close(db: ?*Db) void {
    const d = db orelse return;
    d.db.close();
    gpa.destroy(d);
}

export fn zdb_begin(db: ?*Db, write: c_int, out: ?*?*TxnBox) c_int {
    const o = out orelse return E_INVAL;
    o.* = null;
    const d = db orelse return E_INVAL;
    const box = gpa.create(TxnBox) catch return E_NOMEM;
    box.txn = (if (write != 0) d.db.beginWrite() else d.db.beginRead()) catch |e| {
        gpa.destroy(box);
        return code(e);
    };
    o.* = box;
    return OK;
}

export fn zdb_begin_write_wait(db: ?*Db, timeout_ms: u32, out: ?*?*TxnBox) c_int {
    const o = out orelse return E_INVAL;
    o.* = null;
    const d = db orelse return E_INVAL;
    const box = gpa.create(TxnBox) catch return E_NOMEM;
    box.txn = d.db.beginWriteWait(timeout_ms) catch |e| {
        gpa.destroy(box);
        return code(e);
    };
    o.* = box;
    return OK;
}

export fn zdb_commit(txn: ?*TxnBox) c_int {
    const t = txn orelse return E_INVAL;
    defer gpa.destroy(t);
    t.txn.commit() catch |e| return code(e);
    return OK;
}

export fn zdb_abort(txn: ?*TxnBox) void {
    const t = txn orelse return;
    t.txn.abort();
    gpa.destroy(t);
}

export fn zdb_compact(db: ?*Db, wait_ms: u32, pages_before: ?*u64, pages_after: ?*u64) c_int {
    const d = db orelse return E_INVAL;
    const r = d.db.compact(.{ .wait_ms = wait_ms }) catch |e| return code(e);
    if (pages_before) |p| p.* = r.pages_before;
    if (pages_after) |p| p.* = r.pages_after;
    return OK;
}

export fn zdb_get(txn: ?*TxnBox, key: ?*const anyopaque, klen: usize, val: ?*?*const anyopaque, vlen: ?*usize) c_int {
    const t = txn orelse return E_INVAL;
    const k = bytes(key, klen) orelse return E_INVAL;
    const vo = val orelse return E_INVAL;
    const lo = vlen orelse return E_INVAL;
    const v = (t.txn.get(k) catch |e| return code(e)) orelse return NOTFOUND;
    vo.* = v.ptr;
    lo.* = v.len;
    return OK;
}

export fn zdb_put(txn: ?*TxnBox, key: ?*const anyopaque, klen: usize, val: ?*const anyopaque, vlen: usize) c_int {
    const t = txn orelse return E_INVAL;
    const k = bytes(key, klen) orelse return E_INVAL;
    const v = bytes(val, vlen) orelse return E_INVAL;
    t.txn.put(k, v) catch |e| return code(e);
    return OK;
}

export fn zdb_del(txn: ?*TxnBox, key: ?*const anyopaque, klen: usize) c_int {
    const t = txn orelse return E_INVAL;
    const k = bytes(key, klen) orelse return E_INVAL;
    const existed = t.txn.delete(k) catch |e| return code(e);
    return if (existed) OK else NOTFOUND;
}

export fn zdb_cursor_open(txn: ?*TxnBox, out: ?*?*CursorBox) c_int {
    const o = out orelse return E_INVAL;
    o.* = null;
    const t = txn orelse return E_INVAL;
    const box = gpa.create(CursorBox) catch return E_NOMEM;
    box.cur = t.txn.cursor();
    o.* = box;
    return OK;
}

export fn zdb_cursor_close(cur: ?*CursorBox) void {
    const c = cur orelse return;
    c.cur.deinit();
    gpa.destroy(c);
}

pub const FIRST: c_int = 0;
pub const LAST: c_int = 1;
pub const NEXT: c_int = 2;
pub const PREV: c_int = 3;
pub const SEEK: c_int = 4;

export fn zdb_cursor_get(
    cur: ?*CursorBox,
    op: c_int,
    seek_key: ?*const anyopaque,
    seek_len: usize,
    key: ?*?*const anyopaque,
    klen: ?*usize,
    val: ?*?*const anyopaque,
    vlen: ?*usize,
) c_int {
    const c = cur orelse return E_INVAL;
    const e = switch (op) {
        FIRST => c.cur.first(),
        LAST => c.cur.last(),
        NEXT => c.cur.next(),
        PREV => c.cur.prev(),
        SEEK => c.cur.seek(bytes(seek_key, seek_len) orelse return E_INVAL),
        else => return E_INVAL,
    } catch |err| return code(err);
    const kv = e orelse return NOTFOUND;
    if (key) |p| p.* = kv.key.ptr;
    if (klen) |p| p.* = kv.key.len;
    if (val) |p| p.* = kv.value.ptr;
    if (vlen) |p| p.* = kv.value.len;
    return OK;
}

fn vecIndex(t: *TxnBox, name: ?[*:0]const u8) !zdb.vector.Index {
    const n = name orelse return error.InvalidName;
    return (try zdb.vector.Index.open(&t.txn, std.mem.span(n))) orelse error.IndexNotFound;
}

fn vcode(e: anyerror) c_int {
    return if (e == error.IndexNotFound) E_NOINDEX else code(e);
}

export fn zdb_vec_create(txn: ?*TxnBox, name: ?[*:0]const u8, dim: u32, kind: c_int) c_int {
    const t = txn orelse return E_INVAL;
    const n = name orelse return E_INVAL;
    const k: zdb.vector.Kind = switch (kind) {
        0 => .f32,
        1 => .i8,
        else => return E_INVAL,
    };
    _ = zdb.vector.Index.create(&t.txn, std.mem.span(n), dim, k) catch |e| return code(e);
    return OK;
}

export fn zdb_vec_add(txn: ?*TxnBox, name: ?[*:0]const u8, id: u64, vec: ?[*]const f32, dim: u32) c_int {
    const t = txn orelse return E_INVAL;
    const v = vec orelse return E_INVAL;
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    ix.add(&t.txn, id, v[0..dim]) catch |e| return code(e);
    return OK;
}

export fn zdb_vec_remove(txn: ?*TxnBox, name: ?[*:0]const u8, id: u64) c_int {
    const t = txn orelse return E_INVAL;
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    const existed = ix.remove(&t.txn, id) catch |e| return code(e);
    return if (existed) OK else NOTFOUND;
}

export fn zdb_vec_search(txn: ?*TxnBox, name: ?[*:0]const u8, query: ?[*]const f32, dim: u32, metric: c_int, hits: ?[*]Hit, cap: usize, found: ?*usize) c_int {
    const t = txn orelse return E_INVAL;
    const q = query orelse return E_INVAL;
    const f = found orelse return E_INVAL;
    f.* = 0;
    if (cap == 0) return OK;
    const h = hits orelse return E_INVAL;
    const m: zdb.vector.Metric = switch (metric) {
        0 => .cosine,
        1 => .dot,
        else => return E_INVAL,
    };
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    const tmp = gpa.alloc(zdb.vector.Hit, cap) catch return E_NOMEM;
    defer gpa.free(tmp);
    const n = ix.search(&t.txn, q[0..dim], m, tmp) catch |e| return code(e);
    for (tmp[0..n], h[0..n]) |src, *dst| dst.* = .{ .id = src.id, .score = src.score };
    f.* = n;
    return OK;
}

export fn zdb_vec_ann_enable(txn: ?*TxnBox, name: ?[*:0]const u8, m: u32, ef_construction: u32) c_int {
    const t = txn orelse return E_INVAL;
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    var p: zdb.AnnParams = .{};
    if (m != 0) p.m = std.math.cast(u8, m) orelse return E_INVAL;
    if (ef_construction != 0) p.ef_construction = std.math.cast(u16, ef_construction) orelse return E_INVAL;
    if (!p.valid()) return E_INVAL;
    ix.enableAnn(&t.txn, p) catch |e| return code(e);
    return OK;
}

export fn zdb_vec_ann_disable(txn: ?*TxnBox, name: ?[*:0]const u8) c_int {
    const t = txn orelse return E_INVAL;
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    ix.disableAnn(&t.txn) catch |e| return code(e);
    return OK;
}

export fn zdb_vec_search_ann(txn: ?*TxnBox, name: ?[*:0]const u8, query: ?[*]const f32, dim: u32, ef: u32, hits: ?[*]Hit, cap: usize, found: ?*usize) c_int {
    const t = txn orelse return E_INVAL;
    const q = query orelse return E_INVAL;
    const f = found orelse return E_INVAL;
    f.* = 0;
    if (cap == 0) return OK;
    const h = hits orelse return E_INVAL;
    const ix = vecIndex(t, name) catch |e| return vcode(e);
    const tmp = gpa.alloc(zdb.vector.Hit, cap) catch return E_NOMEM;
    defer gpa.free(tmp);
    const n = ix.searchAnn(&t.txn, q[0..dim], ef, tmp) catch |e| return code(e);
    for (tmp[0..n], h[0..n]) |src, *dst| dst.* = .{ .id = src.id, .score = src.score };
    f.* = n;
    return OK;
}

fn textIndex(name: ?[*:0]const u8) !zdb.text.Index {
    const n = name orelse return error.InvalidName;
    return zdb.text.Index.init(std.mem.span(n));
}

export fn zdb_text_add(txn: ?*TxnBox, name: ?[*:0]const u8, doc: u64, text: ?[*]const u8, len: usize) c_int {
    const t = txn orelse return E_INVAL;
    const s = bytes(text, len) orelse return E_INVAL;
    const ix = textIndex(name) catch |e| return code(e);
    ix.add(&t.txn, doc, s) catch |e| return code(e);
    return OK;
}

export fn zdb_text_remove(txn: ?*TxnBox, name: ?[*:0]const u8, doc: u64) c_int {
    const t = txn orelse return E_INVAL;
    const ix = textIndex(name) catch |e| return code(e);
    const existed = ix.remove(&t.txn, doc) catch |e| return code(e);
    return if (existed) OK else NOTFOUND;
}

export fn zdb_text_search(txn: ?*TxnBox, name: ?[*:0]const u8, query: ?[*]const u8, len: usize, hits: ?[*]Hit, cap: usize, found: ?*usize) c_int {
    const t = txn orelse return E_INVAL;
    const q = bytes(query, len) orelse return E_INVAL;
    const f = found orelse return E_INVAL;
    f.* = 0;
    if (cap == 0) return OK;
    const h = hits orelse return E_INVAL;
    const ix = textIndex(name) catch |e| return code(e);
    const tmp = gpa.alloc(zdb.text.Hit, cap) catch return E_NOMEM;
    defer gpa.free(tmp);
    const n = ix.search(&t.txn, q, tmp) catch |e| return code(e);
    for (tmp[0..n], h[0..n]) |src, *dst| dst.* = .{ .id = src.id, .score = src.score };
    f.* = n;
    return OK;
}

export fn zdb_strerror(c: c_int) [*:0]const u8 {
    return switch (c) {
        OK => "ok",
        NOTFOUND => "not found",
        E_INVAL => "invalid argument",
        E_CORRUPT => "corruption detected (checksum or structure)",
        E_NOTDB => "not a zig_db file",
        E_IO => "I/O error",
        E_NOSPACE => "no space left on device",
        E_NOMEM => "out of memory",
        E_KEYSIZE => "key empty or longer than 511 bytes",
        E_VALSIZE => "value larger than 1 GiB",
        E_READONLY => "read-only transaction or database",
        E_BUSY => "another write transaction is open",
        E_READERS => "too many concurrent readers",
        E_POISONED => "an earlier commit failed; reopen the database",
        E_TXN => "transaction already finished or failed",
        E_NOINDEX => "no such index, or no approximate index on it",
        E_MISMATCH => "index exists with another dimension or kind, or vector length differs",
        E_ACCESS => "file not found or permission denied",
        E_LOCKED => "database is open exclusively, or open elsewhere when exclusive access was asked for",
        E_NOLOCKS => "this filesystem cannot be shared safely between processes",
        E_SESSION => "lock file does not match the processes using this database",
        E_FORKED => "database handle was inherited through fork; open it again",
        else => "unknown error",
    };
}

export fn zdb_version() [*:0]const u8 {
    return "zig_db 0.2.0 (format 1)";
}
