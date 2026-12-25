//! The storage engine: a copy-on-write B+tree over 4 KB pages with dual metapages,
//! one sync per commit, lock-free read snapshots and a persistent freelist.
//! SPEC.md is the contract; the section numbers below refer to it.

const std = @import("std");
const page = @import("page.zig");
const Page = page.Page;
const Ptr = page.Ptr;
const Meta = page.Meta;
const Storage = @import("storage.zig").Storage;
const mutation = @import("mutation.zig");
const file = @import("file.zig");
const sort = @import("sort.zig");
const locks_mod = @import("locks.zig");
const Locks = locks_mod.Locks;
const share_mod = @import("share.zig");
const compact_mod = @import("compact.zig");
const Share = share_mod.Share;

pub const Error = error{
    /// A page failed its checksum or identity check, or the structure is inconsistent.
    Corrupt,
    /// Neither metapage carries the zig_db magic, or the file is at most two pages long and
    /// neither a database nor a creation cut short. It was not changed.
    NotADatabase,
    Io,
    NoSpace,
    OutOfMemory,
    KeyTooLarge,
    EmptyKey,
    ValueTooLarge,
    /// Write on a read transaction or a read-only database.
    ReadOnly,
    /// Another write transaction is open, on this `Db` or in another process.
    WriterActive,
    /// Every reader slot is taken (`Options.max_readers`).
    TooManyReaders,
    /// An earlier commit failed to reach the medium; reopen the database.
    Poisoned,
    /// The transaction was already committed or aborted.
    TxnClosed,
    /// An operation inside this write transaction failed; it can only be aborted.
    TxnFailed,
    /// The file is open exclusively elsewhere, or is open and exclusive access was asked for.
    Locked,
    /// This filesystem or kernel cannot keep several processes apart (SPEC §12.6).
    LockingUnsupported,
    /// `<path>-lock` is not the one the processes using this file share (SPEC §12.2).
    LockFileMismatch,
    /// The file or its lock file was replaced while open; reopen.
    SessionLost,
    /// The `Db` was opened by this process's parent; open it again here (SPEC §12.5).
    Forked,
};

pub const Access = enum {
    /// Any number of processes: one writes at a time, the others read (SPEC §12).
    shared,
    /// This `Db` is the only one; a second open fails with `error.Locked`.
    exclusive,
    /// No locks. The caller guarantees that one `Db` at a time uses the file.
    unlocked,
};

pub const Options = struct {
    read_only: bool = false,
    /// Who else may use the file (`openPath` only; `open` takes no locks).
    access: Access = .shared,
    /// What `sync` means for `openPath` (SPEC §6).
    sync: file.SyncMode = .full,
    /// Concurrent read transactions.
    max_readers: u16 = 126,
    /// Pages the writer keeps between transactions (rounded up to a power of two).
    cache_pages: u32 = 2048,
};

pub const Recovery = struct {
    /// The file was empty (or a creation never completed) and was initialised.
    created: bool = false,
    /// A metapage was rejected: torn by a crash during commit, or corrupted.
    fell_back: bool = false,
    reason: Reason = .none,
    /// Commit id the database opened at.
    txn: u64 = 0,

    pub const Reason = enum { none, meta_invalid, tree_invalid };
};

pub const max_depth = 32;
const ra_pages = 16;
const max_pgno = page.max_pgno;
/// User keys are stored behind a one-byte namespace (§9).
pub const max_user_key = page.max_key - 1;
pub const max_value = page.max_value;

pub const ns_user: u8 = 0x00;
pub const ns_vector: u8 = 0x01;
pub const ns_text: u8 = 0x02;
/// Owned by programs/zig_search, which writes it with `putRaw`.
pub const ns_search: u8 = 0x03;

const reader_free: u64 = 0;
const reader_claimed: u64 = std.math.maxInt(u64);

// ---- page caches --------------------------------------------------------------------
//
// Cached pages are keyed by (pgno, txn) and verified before they enter a cache. A given
// (pgno, txn) names immutable content (reuse of a pgno gets a new txn), so entries never
// go stale and need no invalidation.

const local_slots = 16;

/// A transaction's own page buffers: a page `load` returns lives here until a later load
/// maps to the same slot. Allocated on first use.
const Local = struct {
    keys: [local_slots]Ptr = @splat(Ptr.none),
    block: ?*[local_slots]Page = null,

    inline fn slot(pgno: u64) usize {
        return @intCast((pgno *% 0x9E3779B97F4A7C15 >> 40) & (local_slots - 1));
    }

    fn get(l: *Local, ptr: Ptr) ?*Page {
        const b = l.block orelse return null;
        const i = slot(ptr.pgno);
        if (l.keys[i].pgno == ptr.pgno and l.keys[i].txn == ptr.txn) return &b[i];
        return null;
    }

    /// The buffer for `ptr`'s slot, marked empty until `commit` names it.
    fn claim(l: *Local, allocator: std.mem.Allocator, ptr: Ptr) !*Page {
        if (l.block == null) l.block = try allocator.create([local_slots]Page);
        const i = slot(ptr.pgno);
        l.keys[i] = Ptr.none;
        return &l.block.?[i];
    }

    fn commit(l: *Local, ptr: Ptr) void {
        l.keys[slot(ptr.pgno)] = ptr;
    }

    fn deinit(l: *Local, allocator: std.mem.Allocator) void {
        if (l.block) |b| allocator.destroy(b);
        l.* = .{};
    }
};

/// Verified pages shared by every transaction on every thread. Each slot is taken with a
/// try-lock; a transaction that finds it busy treats it as a miss and reads the file, so
/// no reader ever waits on another.
const Shared = struct {
    slots: []Slot = &.{},
    mask: usize = 0,

    const Slot = struct {
        lock: std.atomic.Value(u32) = .init(0),
        key: Ptr = Ptr.none,
        page: Page = undefined,
    };

    fn init(allocator: std.mem.Allocator, want: u32) !Shared {
        if (want == 0) return .{};
        var n: usize = 16;
        while (n < want) n *= 2;
        const slots = try allocator.alloc(Slot, n);
        for (slots) |*sl| {
            sl.lock = .init(0);
            sl.key = Ptr.none;
        }
        return .{ .slots = slots, .mask = n - 1 };
    }

    fn deinit(c: *Shared, allocator: std.mem.Allocator) void {
        allocator.free(c.slots);
        c.* = .{};
    }

    fn lockSlot(c: *Shared, pgno: u64) ?*Slot {
        if (c.slots.len == 0) return null;
        const sl = &c.slots[@intCast((pgno *% 0x9E3779B97F4A7C15 >> 32) & c.mask)];
        if (sl.lock.cmpxchgStrong(0, 1, .acquire, .monotonic) != null) return null;
        return sl;
    }

    /// Copy the cached page for `ptr` into `dst`; false on a miss or a busy slot.
    fn get(c: *Shared, ptr: Ptr, dst: *Page) bool {
        const sl = c.lockSlot(ptr.pgno) orelse return false;
        defer sl.lock.store(0, .release);
        if (sl.key.pgno != ptr.pgno or sl.key.txn != ptr.txn) return false;
        dst.* = sl.page;
        return true;
    }

    /// Remember a verified page (skipped if the slot is busy).
    fn put(c: *Shared, ptr: Ptr, src: *const Page) void {
        const sl = c.lockSlot(ptr.pgno) orelse return;
        defer sl.lock.store(0, .release);
        sl.page = src.*;
        sl.key = ptr;
    }
};

/// Recycled page buffers for dirty pages (writer only).
const Pool = struct {
    free: std.ArrayList(*Page) = .empty,

    fn get(p: *Pool, allocator: std.mem.Allocator) !*Page {
        if (p.free.pop()) |b| return b;
        return allocator.create(Page);
    }

    fn put(p: *Pool, allocator: std.mem.Allocator, b: *Page) void {
        if (p.free.items.len < 256) {
            p.free.append(allocator, b) catch allocator.destroy(b);
        } else allocator.destroy(b);
    }

    fn deinit(p: *Pool, allocator: std.mem.Allocator) void {
        for (p.free.items) |b| allocator.destroy(b);
        p.free.deinit(allocator);
    }
};

const Pending = struct { txn: u64, pages: std.ArrayList(u64) };

/// A free page and the commit that freed it.
const Aged = struct {
    txn: u64,
    pgno: u64,

    fn less(_: void, a: Aged, b: Aged) bool {
        return if (a.txn != b.txn) a.txn < b.txn else a.pgno < b.pgno;
    }
};

// ---- Db -----------------------------------------------------------------------------

pub const Db = struct {
    allocator: std.mem.Allocator,
    storage: Storage,
    opts: Options,
    recovery: Recovery = .{},

    // Writer-owned state.
    meta: Meta = .{ .txn = 0 },
    meta_slot: u64 = 0,
    poisoned: bool = false,
    /// Free pages any new write transaction may use.
    free_ready: std.ArrayList(u64) = .empty,
    /// Pages freed by commit `txn` that an open reader may still see (§7).
    free_pending: std.ArrayList(Pending) = .empty,
    /// Pages of the freelist chain the current meta points at.
    free_chain: std.ArrayList(u64) = .empty,
    /// Verified pages for every transaction (`Options.cache_pages`).
    shared: Shared = .{},
    /// The writer's own buffers, kept across write transactions.
    wlocal: Local = .{},
    pool: Pool = .{},
    writer_active: std.atomic.Value(bool) = .init(false),

    // Published to readers (seqlock over atomics).
    pub_seq: std.atomic.Value(u64) = .init(0),
    pub_txn: std.atomic.Value(u64) = .init(0),
    pub_root_pgno: std.atomic.Value(u64) = .init(0),
    pub_root_txn: std.atomic.Value(u64) = .init(0),
    pub_entries: std.atomic.Value(u64) = .init(0),
    readers: []std.atomic.Value(u64) = &.{},

    /// Set when the file is locked (shared or exclusive access).
    locks: ?Locks = null,
    /// Set in shared access: the other processes' side of everything above.
    share: ?Share = null,

    /// Called when the Db is closed (owners of the storage, e.g. `openPath`).
    on_close: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void = null,
    on_close_ctx: ?*anyopaque = null,

    /// Open over a caller's storage, with no locks: the caller guarantees that this is the
    /// only `Db` using it.
    pub fn open(allocator: std.mem.Allocator, storage: Storage, opts: Options) Error!*Db {
        const db = try create(allocator, storage, opts);
        errdefer db.destroy();
        try db.openAlone();
        return db;
    }

    /// Open over a storage whose users coordinate through `l` (SPEC §12).
    pub fn openLocked(allocator: std.mem.Allocator, storage: Storage, l: Locks, opts: Options) Error!*Db {
        const db = try create(allocator, storage, opts);
        // `destroy` drops every lock taken so far.
        errdefer db.destroy();
        db.locks = l;
        try Share.enterInit(l);
        if (!mutation.is(.skip_lock_probe) and !try l.enforced(share_mod.init_byte)) return error.LockingUnsupported;
        const others = try Share.othersOpen(l);
        if (opts.access == .exclusive) {
            if (others) return error.Locked;
            try Share.takeExclusive(l);
            try db.openAlone();
        } else {
            db.share = try Share.init(allocator, l, db.readers.len);
            const sh = &db.share.?;
            const joined: ?share_mod.Record = if (!others) null else sh.joinSession() catch |e| blk: {
                // The last of the others may have left since; nobody new can have come in.
                if (e != error.LockFileMismatch or try Share.othersOpen(l)) return e;
                break :blk null;
            };
            if (joined) |rec| {
                // `meta.txn` stays 0, so the first write transaction loads the metapage.
                db.recovery.txn = rec.txn;
            } else {
                try db.openAlone();
                // Without a burnt id the first writer has to do it, as after a crash (§12.2).
                try sh.startSession(db.record(db.meta, if (opts.read_only) db.meta.txn + 1 else 0));
            }
        }
        Share.leaveInit(l);
        return db;
    }

    fn create(allocator: std.mem.Allocator, storage: Storage, opts: Options) Error!*Db {
        const db = try allocator.create(Db);
        db.* = .{ .allocator = allocator, .storage = storage, .opts = opts };
        errdefer db.destroy();
        db.readers = try allocator.alloc(std.atomic.Value(u64), @max(opts.max_readers, 1));
        for (db.readers) |*r| r.* = .init(reader_free);
        db.shared = try Shared.init(allocator, opts.cache_pages);
        return db;
    }

    /// Recover the file with nobody else using it.
    fn openAlone(db: *Db) Error!void {
        try db.recover();
        if (!db.opts.read_only and !mutation.is(.no_txn_burn)) try db.burnTxnId();
        db.publish();
    }

    pub const OpenPathError = Error || file.OpenError;

    const PathOwner = struct { fs: file.FileStorage, locks: locks_mod.FileLocks };

    /// Open the database file at `path`, creating it unless `read_only`. In shared access
    /// `<path>-lock` appears beside it. `close` closes both.
    pub fn openPath(allocator: std.mem.Allocator, path: []const u8, opts: Options) OpenPathError!*Db {
        const own = try allocator.create(PathOwner);
        errdefer allocator.destroy(own);
        own.fs = if (opts.read_only) try file.FileStorage.openExisting(path, opts.sync) else try file.FileStorage.open(path, opts.sync);
        errdefer own.fs.close();
        own.locks = .none;
        if (opts.access != .unlocked) own.locks = try locks_mod.FileLocks.open(path, own.fs.fd, opts.access == .shared);
        errdefer own.locks.close();
        const db = if (opts.access == .unlocked)
            try open(allocator, own.fs.storage(), opts)
        else
            try openLocked(allocator, own.fs.storage(), own.locks.locks(), opts);
        db.on_close = closeFile;
        db.on_close_ctx = own;
        return db;
    }

    fn closeFile(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const own: *PathOwner = @ptrCast(@alignCast(ctx));
        own.locks.close();
        own.fs.close();
        allocator.destroy(own);
    }

    /// Release memory. No I/O. Every transaction must be finished first.
    pub fn close(db: *Db) void {
        std.debug.assert(!db.writer_active.load(.seq_cst));
        const cb = db.on_close;
        const ctx = db.on_close_ctx;
        const allocator = db.allocator;
        db.destroy();
        if (cb) |f| f(ctx.?, allocator);
    }

    fn destroy(db: *Db) void {
        const a = db.allocator;
        // A forked child's copy must not drop the locks its parent still relies on.
        if (db.locks) |l| if (l.owned()) Share.leave(l);
        if (db.share) |*sh| sh.deinit(a);
        db.free_ready.deinit(a);
        for (db.free_pending.items) |*p| p.pages.deinit(a);
        db.free_pending.deinit(a);
        db.free_chain.deinit(a);
        db.shared.deinit(a);
        db.wlocal.deinit(a);
        db.pool.deinit(a);
        a.free(db.readers);
        a.destroy(db);
    }

    /// Number of keys in the latest commit (all namespaces).
    pub fn entryCount(db: *Db) u64 {
        if (db.share) |*sh| if (sh.read()) |rec| return rec.entries else |_| {};
        return db.snapshot().entries;
    }

    fn checkProcess(db: *const Db) Error!void {
        if (db.locks) |l| if (!mutation.is(.skip_fork_check) and !l.owned()) return error.Forked;
    }

    fn record(_: *const Db, m: Meta, inflight: u64) share_mod.Record {
        return .{ .nonce = 0, .inflight = inflight, .txn = m.txn, .root = m.root, .entries = m.entries, .page_count = m.page_count };
    }

    pub fn beginRead(db: *Db) Error!Txn {
        try db.checkProcess();
        var slot_index: ?usize = null;
        for (db.readers, 0..) |*r, i| {
            if (r.cmpxchgStrong(reader_free, reader_claimed, .seq_cst, .seq_cst) == null) {
                slot_index = i;
                break;
            }
        }
        const si = slot_index orelse return error.TooManyReaders;
        // Pin, then confirm the pin happened before the writer could move past it (§7).
        var snap: Snapshot = undefined;
        if (db.share) |*sh| {
            errdefer db.readers[si].store(reader_free, .seq_cst);
            snap = try pinShared(sh);
            db.readers[si].store(snap.txn, .seq_cst);
        } else snap = db.snapshot();
        while (db.share == null) {
            db.readers[si].store(snap.txn, .seq_cst);
            const again = db.snapshot();
            if (again.txn == snap.txn) break;
            snap = again;
        }
        return .{
            .db = db,
            .writable = false,
            .id = snap.txn,
            .root = snap.root,
            .entries = snap.entries,
            .reader_slot = si,
        };
    }

    /// The published commit, locked against reuse of its pages (SPEC §12.3).
    fn pinShared(sh: *Share) Error!Snapshot {
        var rec = try sh.read();
        while (true) {
            try sh.pin(rec.txn);
            const again = sh.read() catch |e| {
                sh.unpin(rec.txn);
                return e;
            };
            if (again.txn == rec.txn or mutation.is(.no_pin_recheck)) return .{ .txn = rec.txn, .root = rec.root, .entries = rec.entries };
            sh.unpin(rec.txn);
            rec = again;
        }
    }

    /// `beginWrite`, retried while another write transaction is open, for up to
    /// `timeout_ms`. Only for a locked `Db` (`openPath`).
    pub fn beginWriteWait(db: *Db, timeout_ms: u32) Error!Txn {
        const l = db.locks orelse return db.beginWrite();
        const start = l.now();
        var wait: u64 = 50 * std.time.ns_per_us;
        while (true) {
            if (db.beginWrite()) |t| return t else |e| if (e != error.WriterActive) return e;
            const spent = l.now() -% start;
            const limit = @as(u64, timeout_ms) * std.time.ns_per_ms;
            if (spent >= limit) return error.WriterActive;
            l.pause(@min(wait, limit - spent));
            wait = @min(wait * 2, 5 * std.time.ns_per_ms);
        }
    }

    pub fn beginWrite(db: *Db) Error!Txn {
        try db.checkProcess();
        if (db.opts.read_only) return error.ReadOnly;
        if (db.poisoned) return error.Poisoned;
        if (db.writer_active.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) return error.WriterActive;
        errdefer db.writer_active.store(false, .seq_cst);
        if (db.share) |*sh| {
            if (!try sh.tryWriter() and !mutation.is(.no_writer_lock)) return error.WriterActive;
        }
        errdefer if (db.share) |*sh| sh.dropWriter();
        if (db.share) |*sh| try db.catchUp(sh);
        if (db.meta.txn >= page.max_txn - 2) return error.Corrupt;
        try db.releasePending();
        return .{
            .db = db,
            .writable = true,
            .id = db.meta.txn + 1,
            .root = db.meta.root,
            .entries = db.meta.entries,
            .page_count = db.meta.page_count,
        };
    }

    /// Shorten the file by moving live pages towards its start (SPEC §13).
    pub const compact = compact_mod.compact;

    /// Under the writer lock: bring the writer's state to the published commit (SPEC §12.4).
    fn catchUp(db: *Db, sh: *Share) Error!void {
        const rec = try sh.read();
        sh.seq = rec.seq;
        if (rec.inflight != 0) return db.takeOver(sh, rec);
        if (rec.txn == db.meta.txn) return;
        if (mutation.is(.no_handoff_reload) and db.meta.txn != 0) return;
        db.meta.txn = 0; // nothing loaded, should any of this fail
        const found = try db.metaNamed(rec.txn);
        try db.loadFreelist(found.meta, .shared);
        db.meta = found.meta;
        db.meta_slot = found.slot;
        db.publish();
    }

    /// The last writer died or failed during its commit. The published commit is intact;
    /// republish it under an id nobody can have written a page with (SPEC §12.5).
    fn takeOver(db: *Db, sh: *Share, rec: share_mod.Record) Error!void {
        db.meta.txn = 0;
        const found = try db.metaNamed(rec.txn);
        try db.loadFreelist(found.meta, .shared);
        var m = found.meta;
        m.txn = @max(rec.txn, rec.inflight, found.other_txn);
        if (m.txn >= page.max_txn - 2) return error.Corrupt;
        m.txn += 1;
        db.meta_slot = found.slot;
        // Published by a read-only first process, it may never have been synced.
        try db.syncAdopted(found.meta, found.slot);
        if (mutation.is(.no_takeover_burn)) {
            db.meta = found.meta;
        } else db.writeMetaAndSync(m) catch |e| {
            db.meta.txn = 0;
            return e;
        };
        try sh.write(db.record(db.meta, 0));
        db.publish();
    }

    /// Under the writer lock, with `meta` durable: cut off what lies past its pages. False
    /// if the file could not be shortened; it is then correct but longer than needed.
    pub fn truncateToCount(db: *Db) bool {
        const want = (db.meta.page_count - @intFromBool(mutation.is(.truncate_short))) * page.size;
        const len = db.storage.size() catch return false;
        if (len > want) db.storage.truncate(want) catch return false;
        return true;
    }

    const NamedMeta = struct { meta: Meta, slot: u64, other_txn: u64 };

    /// The metapage of commit `txn`, and the id in the other slot (0 if that is invalid).
    fn metaNamed(db: *Db, txn: u64) Error!NamedMeta {
        var buf: Page = undefined;
        var metas: [2]?Meta = undefined;
        for (&metas, 0..) |*m, slot| {
            try db.storage.read(&buf, slot * page.size);
            m.* = page.readMeta(&buf, slot);
        }
        for (metas, 0..) |maybe, slot| {
            const m = maybe orelse continue;
            if (m.txn != txn) continue;
            if (!m.root.isNone() and !ptrInBounds(m, m.root, 1)) return error.Corrupt;
            return .{ .meta = m, .slot = slot, .other_txn = if (metas[1 - slot]) |o| o.txn else 0 };
        }
        return error.Corrupt;
    }

    /// Move pages freed by commits no open reader can see into `free_ready` (§7).
    fn releasePending(db: *Db) !void {
        var oldest = db.meta.txn;
        if (db.share) |*sh| {
            oldest = try sh.oldestPin(oldest);
        } else if (!mutation.is(.reuse_reader_pages)) {
            for (db.readers) |*r| {
                const v = r.load(.seq_cst);
                if (v != reader_free and v < oldest) oldest = v;
            }
        }
        var done: usize = 0;
        // Drop the moved entries even if an append runs out of memory part way.
        defer if (done > 0) {
            const rest = db.free_pending.items.len - done;
            std.mem.copyForwards(Pending, db.free_pending.items[0..rest], db.free_pending.items[done..]);
            db.free_pending.shrinkRetainingCapacity(rest);
        };
        while (done < db.free_pending.items.len and db.free_pending.items[done].txn <= oldest) : (done += 1) {
            const p = &db.free_pending.items[done];
            try db.free_ready.appendSlice(db.allocator, p.pages.items);
            p.pages.deinit(db.allocator);
        }
    }

    const Snapshot = struct { txn: u64, root: Ptr, entries: u64 };

    fn snapshot(db: *Db) Snapshot {
        while (true) {
            const s1 = db.pub_seq.load(.seq_cst);
            if (s1 & 1 != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            const snap: Snapshot = .{
                .txn = db.pub_txn.load(.seq_cst),
                .root = .{ .pgno = db.pub_root_pgno.load(.seq_cst), .txn = db.pub_root_txn.load(.seq_cst) },
                .entries = db.pub_entries.load(.seq_cst),
            };
            if (db.pub_seq.load(.seq_cst) == s1) return snap;
        }
    }

    fn publish(db: *Db) void {
        const s = db.pub_seq.load(.seq_cst);
        db.pub_seq.store(s + 1, .seq_cst);
        db.pub_txn.store(db.meta.txn, .seq_cst);
        db.pub_root_pgno.store(db.meta.root.pgno, .seq_cst);
        db.pub_root_txn.store(db.meta.root.txn, .seq_cst);
        db.pub_entries.store(db.meta.entries, .seq_cst);
        db.pub_seq.store(s + 2, .seq_cst);
    }

    // ---- recovery (§5) ----------------------------------------------------------------

    fn recover(db: *Db) Error!void {
        const bufs = try db.allocator.alloc(Page, 2);
        defer db.allocator.free(bufs);
        try db.storage.read(&bufs[0], 0);
        try db.storage.read(&bufs[1], page.size);

        const metas: [2]?Meta = .{ page.readMeta(&bufs[0], 0), page.readMeta(&bufs[1], 1) };
        const checks = [2]page.MetaCheck{ page.metaCheck(&bufs[0], 0), page.metaCheck(&bufs[1], 1) };
        if (metas[0] == null and metas[1] == null) {
            const len = try db.storage.size();
            if (unfinishedCreation(&bufs[0], len)) return db.initFresh();
            if (len <= 2 * page.size) return error.NotADatabase;
            if (checks[0] == .no_magic and checks[1] == .no_magic) return error.NotADatabase;
            return error.Corrupt;
        }
        // A slot that has the magic but fails its checks was torn or corrupted.
        for (checks) |c| if (c == .bad) {
            db.recovery.fell_back = true;
            db.recovery.reason = .meta_invalid;
        };

        var order: [2]u64 = .{ 0, 1 };
        if (metas[0] == null or (metas[1] != null and metas[1].?.txn > metas[0].?.txn)) order = .{ 1, 0 };
        for (order, 0..) |slot, rank| {
            const m = metas[slot] orelse continue;
            if (try db.walkCommit(m, .check)) {
                if (rank > 0) {
                    db.recovery.fell_back = true;
                    db.recovery.reason = .tree_invalid;
                }
                db.meta = m;
                db.meta_slot = slot;
                db.recovery.txn = m.txn;
                return db.loadFreelist(m, .alone);
            }
        }
        return error.Corrupt;
    }

    /// The commit every database starts with. Its metapage has been the same 4096 bytes in
    /// every version, which is what lets a creation cut short be told from a foreign file.
    const first_meta: Meta = .{ .txn = 1 };

    /// Whether a file without a valid metapage, `len` bytes long and beginning with `first`
    /// (zeros past its end), is what a power cut or a kill inside `initFresh` leaves: nothing,
    /// or the start of the first metapage and then zeros. Page 1 is written only once page 0
    /// is durable, so such a file never reaches into it (SPEC §5).
    fn unfinishedCreation(first: *const Page, len: u64) bool {
        if (mutation.is(.create_over_any_small)) return len <= 2 * page.size;
        if (mutation.is(.create_over_empty_only)) return len == 0;
        if (len > page.size and !mutation.is(.create_over_long)) return false;
        var whole: Page = undefined;
        page.writeMeta(&whole, 0, first_meta);
        const same = std.mem.findDiff(u8, first, &whole) orelse page.size;
        if (mutation.is(.create_over_torn_garbage)) return len == 0 or same > 0;
        return std.mem.allEqual(u8, first[same..], 0);
    }

    fn initFresh(db: *Db) Error!void {
        if (db.opts.read_only) return error.ReadOnly;
        const m = first_meta;
        var buf: Page = undefined;
        page.writeMeta(&buf, 0, m);
        try db.storage.write(&buf, 0);
        try db.storage.sync();
        db.meta = m;
        db.meta_slot = 0;
        db.recovery = .{ .created = true, .txn = 1 };
    }

    /// A meta-only commit that takes the next transaction id durably before any data
    /// page is written with it (§5).
    fn burnTxnId(db: *Db) Error!void {
        var m = db.meta;
        if (m.txn >= page.max_txn - 2) return error.Corrupt;
        m.txn += 1;
        // The burn overwrites the commit before the adopted one, so that has to be on the
        // medium first.
        if (!db.recovery.created) try db.syncAdopted(db.meta, db.meta_slot);
        try db.writeMetaAndSync(m);
    }

    /// Make the commit `m`, found in `slot`, durable. Its writer may have died before its
    /// sync, or seen the sync fail; then it can be read only from the OS cache, and after a
    /// failed sync no later one writes those pages by itself. So write them once more.
    fn syncAdopted(db: *Db, m: Meta, slot: u64) Error!void {
        if (mutation.is(.burn_before_sync)) return;
        if (!mutation.is(.trust_cached_commit)) {
            if (!try db.walkCommit(m, .rewrite)) return error.Corrupt;
            var buf: Page = undefined;
            page.writeMeta(&buf, slot, m);
            try db.storage.write(&buf, slot * page.size);
        }
        try db.storage.sync();
    }

    /// Pages the file has room for: a bound on every walk that no field in it can raise.
    pub fn filePages(db: *Db) Error!u64 {
        return pagesFor(try db.storage.size(), page.size);
    }

    fn ptrInBounds(m: Meta, p: Ptr, span: u64) bool {
        return p.pgno >= 2 and p.pgno <= m.page_count and span <= m.page_count - p.pgno and
            p.txn >= 1 and p.txn <= m.txn;
    }

    const WalkMode = enum { check, rewrite };

    /// Whether every page the transaction of `m` wrote is intact (§5). `.rewrite` also
    /// writes each of them again, unchanged.
    fn walkCommit(db: *Db, m: Meta, mode: WalkMode) Error!bool {
        if (!m.root.isNone()) {
            if (!ptrInBounds(m, m.root, 1)) return false;
            if (m.root.txn == m.txn) {
                const scratch = try db.allocator.alloc(Page, max_depth);
                defer db.allocator.free(scratch);
                // A sound commit has at most one path to each of its pages, all in the file.
                var budget = @min(m.page_count, try db.filePages());
                if (!try db.walkTree(m, m.root, scratch, 0, &budget, mode)) return false;
            }
        }
        if (m.free.isNone()) return m.free_count == 0;
        if (!ptrInBounds(m, m.free, 1)) return false;
        if (m.free.txn != m.txn) return true;
        var buf: Page = undefined;
        var p = m.free.pgno;
        var total: u64 = 0;
        var hops: u64 = 0;
        const max_hops = @min(m.page_count, try db.filePages());
        while (p != 0) : (hops += 1) {
            if (hops > max_hops) return false;
            const ptr: Ptr = .{ .pgno = p, .txn = m.txn };
            if (!ptrInBounds(m, ptr, 1)) return false;
            if (!try db.readVerified(&buf, ptr, .freelist)) return false;
            if (mode == .rewrite) try db.storage.write(&buf, p * page.size);
            total += page.count(&buf);
            p = page.next(&buf);
        }
        return total == m.free_count;
    }

    fn walkTree(db: *Db, m: Meta, ptr: Ptr, scratch: []Page, depth: usize, budget: *u64, mode: WalkMode) Error!bool {
        if (depth >= max_depth or budget.* == 0) return false;
        budget.* -= 1;
        const buf = &scratch[depth];
        if (!try db.readVerified(buf, ptr, .tree)) return false;
        if (mode == .rewrite) try db.storage.write(buf, ptr.pgno * page.size);
        const n = page.count(buf);
        var i: usize = 0;
        if (page.kind(buf) == .branch) {
            while (i < n) : (i += 1) {
                const c = page.childAt(buf, i);
                if (!ptrInBounds(m, c, 1)) return false;
                if (c.txn == m.txn and !try db.walkTree(m, c, scratch, depth + 1, budget, mode)) return false;
            }
            return true;
        }
        while (i < n) : (i += 1) {
            switch (page.leafValue(buf, i)) {
                .inline_ => {},
                .big => |b| {
                    const span = overflowPages(b.len);
                    if (!ptrInBounds(m, b.ptr, span)) return false;
                    if (b.ptr.txn != m.txn) continue;
                    if (span > budget.*) return false;
                    budget.* -= span;
                    var ov: Page = undefined;
                    var j: u64 = 0;
                    while (j < span) : (j += 1) {
                        if (!try db.readVerified(&ov, .{ .pgno = b.ptr.pgno + j, .txn = b.ptr.txn }, .overflow)) return false;
                        if (page.count(&ov) != overflowChunk(b.len, j)) return false;
                        if (mode == .rewrite) try db.storage.write(&ov, (b.ptr.pgno + j) * page.size);
                    }
                },
            }
        }
        return true;
    }

    /// Load the free pages of `m`. `.alone`: nobody else can be reading, so all are
    /// reusable. `.shared`: other processes may still read some; the tags say which (§12.4).
    fn loadFreelist(db: *Db, m: Meta, how: enum { alone, shared }) Error!void {
        const a = db.allocator;
        db.free_ready.clearRetainingCapacity();
        db.free_chain.clearRetainingCapacity();
        for (db.free_pending.items) |*p| p.pages.deinit(a);
        db.free_pending.clearRetainingCapacity();
        var aged: std.ArrayList(Aged) = .empty;
        defer aged.deinit(a);

        var buf: Page = undefined;
        var p = m.free;
        var hops: u64 = 0;
        var total: u64 = 0;
        const max_hops = if (p.isNone()) 0 else @min(m.page_count, try db.filePages());
        while (!p.isNone()) : (hops += 1) {
            if (hops > max_hops or !ptrInBounds(m, p, 1)) return error.Corrupt;
            if (!try db.readVerified(&buf, p, .freelist)) return error.Corrupt;
            try db.free_chain.append(a, p.pgno);
            const n = page.count(&buf);
            const tag: page.FreeTag = if (how == .alone or mutation.is(.ignore_free_tags)) .ready else page.freeTag(&buf);
            total += n;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const no = page.freeAt(&buf, i);
                if (no < 2 or no >= m.page_count) return error.Corrupt;
                switch (tag) {
                    .ready => try db.free_ready.append(a, no),
                    .none => try aged.append(a, .{ .txn = m.free.txn, .pgno = no }),
                    .aged => try aged.append(a, .{ .txn = m.free.txn -| page.freeAge(&buf, i), .pgno = no }),
                }
            }
            p = .{ .pgno = page.next(&buf), .txn = m.free.txn };
        }
        if (total != m.free_count) return error.Corrupt;
        // Every page past the end of the file is free. Otherwise pages are missing, or the
        // count is wrong and the next page would land far beyond the end: not a file to write.
        // (Page 1 may not be there yet: a creation cut short.)
        if (!db.opts.read_only and m.page_count > @max(2, try db.filePages()) +| total) return error.Corrupt;

        sort.heapSort(Aged, aged.items, {}, Aged.less);
        for (aged.items) |x| {
            const list = db.free_pending.items;
            if (list.len == 0 or list[list.len - 1].txn != x.txn) try db.free_pending.append(a, .{ .txn = x.txn, .pages = .empty });
            try db.free_pending.items[db.free_pending.items.len - 1].pages.append(a, x.pgno);
        }
    }

    const Want = enum { tree, overflow, freelist };

    /// Read `ptr` into `buf` and check it (§3). False = the page is not what `ptr` names.
    fn readVerified(db: *Db, buf: *Page, ptr: Ptr, want: Want) Error!bool {
        if (ptr.pgno >= max_pgno) return false;
        try db.storage.read(buf, ptr.pgno * page.size);
        return pageOk(buf, ptr, want);
    }

    // ---- commit (§4) ------------------------------------------------------------------

    fn writeMetaAndSync(db: *Db, m: Meta) Error!void {
        const slot: u64 = if (mutation.is(.same_meta_slot)) db.meta_slot else 1 - db.meta_slot;
        var buf: Page = undefined;
        page.writeMeta(&buf, slot, m);
        if (mutation.is(.meta_after_fsync)) {
            try db.storage.sync();
            try db.storage.write(&buf, slot * page.size);
        } else {
            try db.storage.write(&buf, slot * page.size);
            if (!mutation.is(.skip_fsync)) try db.storage.sync();
        }
        db.meta = m;
        db.meta_slot = slot;
    }
};

fn pageOk(buf: *const Page, ptr: Ptr, want: Db.Want) bool {
    if (!mutation.is(.skip_checksum) and !page.checksumOk(buf)) return false;
    if (page.pgno(buf) != ptr.pgno or page.txnOf(buf) != ptr.txn) return false;
    return switch (want) {
        .tree => page.nodeSane(buf),
        .overflow => page.kind(buf) == .overflow and page.count(buf) <= page.overflow_capacity and page.count(buf) > 0,
        .freelist => page.kind(buf) == .freelist and page.count(buf) <= page.freelist_capacity,
    };
}

pub fn overflowPages(len: u64) u64 {
    return (len + page.overflow_capacity - 1) / page.overflow_capacity;
}

fn pagesFor(n: u64, per_page: u64) u64 {
    return (n + per_page - 1) / per_page;
}

fn overflowChunk(len: u64, j: u64) u64 {
    const start = j * page.overflow_capacity;
    return @min(page.overflow_capacity, len - start);
}

// ---- transactions -------------------------------------------------------------------

const Level = struct { page: *Page, idx: usize };

const Path = struct {
    levels: [max_depth]Level = undefined,
    len: usize = 0,

    fn push(p: *Path, pg: *Page, idx: usize) Error!void {
        if (p.len == max_depth) return error.Corrupt;
        p.levels[p.len] = .{ .page = pg, .idx = idx };
        p.len += 1;
    }
};

pub const Txn = struct {
    db: *Db,
    writable: bool,
    /// Read: the commit this snapshot pins. Write: the id this transaction commits as.
    id: u64,
    root: Ptr,
    entries: u64,
    done: bool = false,
    failed: bool = false,
    reader_slot: usize = 0,
    /// Read transactions' own page buffers (write transactions use `Db.wlocal`).
    rlocal: Local = .{},
    /// One overflow run read in a single call.
    run_buf: std.ArrayList(u8) = .empty,
    /// Readahead window for cursors walking values in overflow pages.
    ra: ?*[ra_pages]Page = null,
    ra_start: u64 = 0,
    ra_valid: bool = false,
    val_buf: std.ArrayList(u8) = .empty,
    /// Bumped by every modification so cursors know to re-seek.
    gen: u64 = 0,

    // Write transactions only.
    dirty: std.AutoHashMapUnmanaged(u64, *Page) = .empty,
    /// Committed pages this transaction replaced or deleted.
    freed: std.ArrayList(u64) = .empty,
    /// Pages this transaction allocated and freed again: reusable at once.
    loose: std.ArrayList(u64) = .empty,
    /// Pages taken from `Db.free_ready` (returned on abort).
    taken: std.ArrayList(u64) = .empty,
    page_count: u64 = 0,
    /// compact(): allocate only from here, lowest pages first.
    low: ?*compact_mod.LowPages = null,
    /// compact(): drop reusable pages at the end of the file (SPEC §13).
    trim: bool = false,
    truncate_failed: bool = false,
    /// Commit even with nothing changed (a trim alone changes no page).
    force: bool = false,

    // ---- reads ------------------------------------------------------------------------

    pub fn alloc(self: *Txn) std.mem.Allocator {
        return self.db.allocator;
    }

    /// The database's allocator (for index layers built on the transaction).
    pub fn allocator(self: *Txn) std.mem.Allocator {
        return self.db.allocator;
    }

    /// The page `ptr` names, verified. Valid until the next load on this transaction.
    pub fn load(self: *Txn, ptr: Ptr, want: Db.Want) Error!*Page {
        if (self.writable and ptr.txn == self.id) return self.dirty.get(ptr.pgno) orelse error.Corrupt;
        if (ptr.pgno >= max_pgno) return error.Corrupt;
        const local = if (self.writable) &self.db.wlocal else &self.rlocal;
        if (local.get(ptr)) |p| return p;
        const buf = try local.claim(self.alloc(), ptr);
        if (!self.db.shared.get(ptr, buf)) {
            try self.db.storage.read(buf, ptr.pgno * page.size);
            if (!pageOk(buf, ptr, want)) return error.Corrupt;
            self.db.shared.put(ptr, buf);
        }
        local.commit(ptr);
        return buf;
    }

    fn checkOpen(self: *Txn) Error!void {
        if (self.done) return error.TxnClosed;
    }

    pub fn checkWrite(self: *Txn) Error!void {
        if (self.done) return error.TxnClosed;
        if (!self.writable) return error.ReadOnly;
        if (self.failed) return error.TxnFailed;
    }

    /// Value stored under the internal key, or null. Valid until the next call on `self`.
    pub fn getRaw(self: *Txn, key: []const u8) Error!?[]const u8 {
        try self.checkOpen();
        var ptr = self.root;
        if (ptr.isNone()) return null;
        var depth: usize = 0;
        while (depth < max_depth) : (depth += 1) {
            const p = try self.load(ptr, .tree);
            if (page.kind(p) == .branch) {
                ptr = page.childAt(p, page.searchBranch(p, key));
                continue;
            }
            const s = page.searchLeaf(p, key);
            if (!s.found) return null;
            return try self.valueOf(p, s.index);
        }
        return error.Corrupt;
    }

    fn valueOf(self: *Txn, p: *const Page, i: usize) Error![]const u8 {
        return switch (page.leafValue(p, i)) {
            .inline_ => |v| v,
            .big => |b| try self.readOverflow(b.ptr, b.len, &self.val_buf, false),
        };
    }

    /// The value in the overflow run at `ptr`, assembled in `out`. `scan`: a cursor is
    /// walking values, so read ahead past this run.
    pub fn readOverflow(self: *Txn, ptr: Ptr, len: u32, out: *std.ArrayList(u8), scan: bool) Error![]const u8 {
        const span = overflowPages(len);
        if (ptr.pgno >= max_pgno) return error.Corrupt;
        const own = self.writable and ptr.txn == self.id;
        // Memory for a long value only if the file is long enough to hold it.
        if (!own and span > 64 and ptr.pgno + span > try self.db.filePages()) return error.Corrupt;
        try out.resize(self.alloc(), len);
        if (!own and !(scan and span <= ra_pages / 2)) {
            // The whole run in one read.
            try self.run_buf.resize(self.alloc(), @intCast(span * page.size));
            try self.db.storage.read(self.run_buf.items, ptr.pgno * page.size);
        }
        var j: u64 = 0;
        while (j < span) : (j += 1) {
            const pp: Ptr = .{ .pgno = ptr.pgno + j, .txn = ptr.txn };
            const src: *const Page = if (own)
                self.dirty.get(pp.pgno) orelse return error.Corrupt
            else if (scan and span <= ra_pages / 2)
                try self.readAhead(pp)
            else blk: {
                const p: *const Page = @ptrCast(self.run_buf.items[@intCast(j * page.size)..].ptr);
                if (!pageOk(p, pp, .overflow)) return error.Corrupt;
                break :blk p;
            };
            const n = overflowChunk(len, j);
            if (page.count(src) != n) return error.Corrupt;
            const start: usize = @intCast(j * page.overflow_capacity);
            @memcpy(out.items[start..][0..@intCast(n)], src[page.header_size..][0..@intCast(n)]);
        }
        return out.items;
    }

    /// Overflow page `pp` through the readahead window, refilled from `pp` on a miss.
    /// Pages this snapshot can see were written before it began and never change, so
    /// window bytes for them are current; a page that fails verification is re-read.
    fn readAhead(self: *Txn, pp: Ptr) Error!*const Page {
        if (self.ra == null) self.ra = try self.alloc().create([ra_pages]Page);
        const win = self.ra.?;
        if (self.ra_valid and pp.pgno >= self.ra_start and pp.pgno < self.ra_start + ra_pages) {
            const p = &win[@intCast(pp.pgno - self.ra_start)];
            if (pageOk(p, pp, .overflow)) return p;
        }
        self.ra_valid = false;
        try self.db.storage.read(std.mem.sliceAsBytes(win), pp.pgno * page.size);
        self.ra_start = pp.pgno;
        self.ra_valid = true;
        if (!pageOk(&win[0], pp, .overflow)) return error.Corrupt;
        return &win[0];
    }

    pub fn cursorRaw(self: *Txn) Cursor {
        return .{ .txn = self, .ns = null };
    }

    // ---- user namespace ---------------------------------------------------------------

    fn userKey(buf: *[page.max_key]u8, key: []const u8) Error![]const u8 {
        if (key.len == 0) return error.EmptyKey;
        if (key.len > max_user_key) return error.KeyTooLarge;
        buf[0] = ns_user;
        @memcpy(buf[1..][0..key.len], key);
        return buf[0 .. key.len + 1];
    }

    pub fn get(self: *Txn, key: []const u8) Error!?[]const u8 {
        var kb: [page.max_key]u8 = undefined;
        return self.getRaw(try userKey(&kb, key));
    }

    pub fn put(self: *Txn, key: []const u8, value: []const u8) Error!void {
        var kb: [page.max_key]u8 = undefined;
        return self.putRaw(try userKey(&kb, key), value);
    }

    /// Returns whether the key existed.
    pub fn delete(self: *Txn, key: []const u8) Error!bool {
        var kb: [page.max_key]u8 = undefined;
        return self.deleteRaw(try userKey(&kb, key));
    }

    /// Ordered cursor over the user keys.
    pub fn cursor(self: *Txn) Cursor {
        return .{ .txn = self, .ns = ns_user };
    }

    /// Keys in the user namespace (the database total counts index entries too).
    pub fn entryCountAll(self: *const Txn) u64 {
        return self.entries;
    }

    // ---- writes -----------------------------------------------------------------------

    fn allocPage(self: *Txn) Error!u64 {
        if (self.low) |low| if (low.peek(1, std.math.maxInt(u64))) |at| {
            try self.taken.append(self.alloc(), low.start(at));
            return low.take(at, 1);
        };
        if (self.loose.pop()) |p| return p;
        if (self.db.free_ready.getLastOrNull()) |p| {
            // Record it for abort before taking it, so running out of memory loses nothing.
            try self.taken.append(self.alloc(), p);
            _ = self.db.free_ready.pop();
            return p;
        }
        return self.extend(1);
    }

    /// `k` new pages at the end of the file.
    fn extend(self: *Txn, k: u64) Error!u64 {
        const first = self.page_count;
        if (k > max_pgno - first) return error.NoSpace;
        self.page_count = first + k;
        return first;
    }

    /// `k` contiguous pages: a run from the free set, else the end of the file.
    fn allocRun(self: *Txn, k: u64) Error!u64 {
        if (k == 1) return self.allocPage();
        const fr = &self.db.free_ready;
        if (fr.items.len >= k) {
            sort.sortU64(fr.items);
            var i: usize = 0;
            const kk: usize = @intCast(k);
            while (i + kk <= fr.items.len) : (i += 1) {
                if (fr.items[i + kk - 1] - fr.items[i] == k - 1) {
                    const first = fr.items[i];
                    try self.taken.appendSlice(self.alloc(), fr.items[i..][0..kk]);
                    std.mem.copyForwards(u64, fr.items[i..], fr.items[i + kk ..]);
                    fr.shrinkRetainingCapacity(fr.items.len - kk);
                    return first;
                }
            }
        }
        return self.extend(k);
    }

    pub fn addDirty(self: *Txn, no: u64) Error!*Page {
        // A page can be handed out twice only if the freelist names it twice.
        if (self.dirty.contains(no)) return error.Corrupt;
        const buf = try self.db.pool.get(self.alloc());
        self.dirty.put(self.alloc(), no, buf) catch |e| {
            self.db.pool.put(self.alloc(), buf);
            return e;
        };
        return buf;
    }

    fn newNode(self: *Txn, k: page.Kind) Error!*Page {
        const no = try self.allocPage();
        const buf = try self.addDirty(no);
        page.initNode(buf, k, no, self.id);
        return buf;
    }

    fn freePage(self: *Txn, ptr: Ptr) Error!void {
        if (ptr.txn == self.id) {
            if (self.dirty.fetchRemove(ptr.pgno)) |kv| self.db.pool.put(self.alloc(), kv.value);
            try self.loose.append(self.alloc(), ptr.pgno);
        } else {
            try self.freed.append(self.alloc(), ptr.pgno);
        }
    }

    /// Make the page `ptr` names writable in this transaction (copy on write), updating
    /// `ptr` to the copy.
    pub fn touch(self: *Txn, ptr: *Ptr) Error!*Page {
        if (ptr.txn == self.id) return self.dirty.get(ptr.pgno) orelse error.Corrupt;
        const src = try self.load(ptr.*, .tree);
        const no = try self.allocPage();
        const buf = try self.addDirty(no);
        @memcpy(buf, src);
        page.setIdentity(buf, no, self.id);
        try self.freed.append(self.alloc(), ptr.pgno);
        ptr.* = .{ .pgno = no, .txn = self.id };
        return buf;
    }

    fn touchChild(self: *Txn, parent: *Page, i: usize) Error!*Page {
        var c = page.childAt(parent, i);
        const p = try self.touch(&c);
        page.setChildAt(parent, i, c);
        return p;
    }

    /// Root-to-leaf path for `key` with every page on it writable.
    fn touchPath(self: *Txn, key: []const u8) Error!Path {
        var path: Path = .{};
        var p = try self.touch(&self.root);
        while (true) {
            if (page.kind(p) == .leaf) {
                try path.push(p, page.searchLeaf(p, key).index);
                return path;
            }
            const i = page.searchBranch(p, key);
            try path.push(p, i);
            p = try self.touchChild(p, i);
        }
    }

    pub fn putRaw(self: *Txn, key: []const u8, value: []const u8) Error!void {
        try self.checkWrite();
        if (key.len == 0) return error.EmptyKey;
        if (key.len > page.max_key) return error.KeyTooLarge;
        if (value.len > max_value) return error.ValueTooLarge;
        self.putInner(key, value) catch |e| {
            self.failed = true;
            return e;
        };
    }

    fn putInner(self: *Txn, key: []const u8, value: []const u8) Error!void {
        self.gen +%= 1;
        // `value` may lie in a page buffer of this transaction (what `get` returned), so it
        // is copied before anything loads or changes a page.
        var cell_buf: [page.max_cell]u8 = undefined;
        const cell = if (page.needsOverflow(key.len, value.len)) blk: {
            const ov = try self.writeOverflow(value);
            break :blk page.buildLeafCell(&cell_buf, key, .{ .big = .{ .ptr = ov, .len = @intCast(value.len) } });
        } else page.buildLeafCell(&cell_buf, key, .{ .inline_ = value });

        if (self.root.isNone()) {
            const leaf = try self.newNode(.leaf);
            self.root = .{ .pgno = page.pgno(leaf), .txn = self.id };
        }
        var path = try self.touchPath(key);
        const leaf = path.levels[path.len - 1].page;
        const s = page.searchLeaf(leaf, key);

        if (s.found) {
            switch (page.leafValue(leaf, s.index)) {
                .inline_ => {},
                .big => |b| try self.freeOverflow(b.ptr, b.len),
            }
            page.removeCell(leaf, s.index);
        } else {
            self.entries +|= 1;
        }
        if (page.insertCell(leaf, s.index, cell)) return;
        try self.splitLeaf(&path, cell, s.index);
    }

    fn writeOverflow(self: *Txn, value: []const u8) Error!Ptr {
        const span = overflowPages(value.len);
        const first = try self.allocRun(span);
        try self.fillOverflow(first, value);
        return .{ .pgno = first, .txn = self.id };
    }

    /// Write `value` into the pages from `first`, which this transaction owns.
    pub fn fillOverflow(self: *Txn, first: u64, value: []const u8) Error!void {
        const span = overflowPages(value.len);
        var j: u64 = 0;
        while (j < span) : (j += 1) {
            const buf = try self.addDirty(first + j);
            page.initHeader(buf, .overflow, first + j, self.id);
            const n: usize = @intCast(overflowChunk(value.len, j));
            const start: usize = @intCast(j * page.overflow_capacity);
            page.setCount(buf, @intCast(n));
            @memcpy(buf[page.header_size..][0..n], value[start..][0..n]);
            @memset(buf[page.header_size + n ..], 0);
        }
    }

    pub fn freeOverflow(self: *Txn, ptr: Ptr, len: u32) Error!void {
        const span = overflowPages(len);
        var j: u64 = 0;
        while (j < span) : (j += 1) try self.freePage(.{ .pgno = ptr.pgno + j, .txn = ptr.txn });
    }

    const max_cells = page.size / 8;

    /// The cells of `p` with `extra` inserted at `at`, as slices into `copy`.
    fn gatherCells(p: *const Page, copy: *Page, extra: []const u8, at: usize, out: *[max_cells][]const u8) usize {
        copy.* = p.*;
        const n = page.count(copy);
        var k: usize = 0;
        var i: usize = 0;
        while (i <= n) : (i += 1) {
            if (i == at) {
                out[k] = extra;
                k += 1;
            }
            if (i < n) {
                out[k] = page.cell(copy, i);
                k += 1;
            }
        }
        return k;
    }

    /// Split point: the smallest s with both halves within the page, nearest to half.
    fn chooseSplit(cells: []const []const u8, right_adjust: isize) usize {
        var total: usize = 0;
        for (cells) |c| total += c.len + 2;
        var left: usize = 0;
        var best: usize = 1;
        var best_diff: usize = std.math.maxInt(usize);
        var s: usize = 1;
        while (s < cells.len) : (s += 1) {
            left += cells[s - 1].len + 2;
            const right_i: isize = @as(isize, @intCast(total - left)) + right_adjust;
            const right: usize = @intCast(@max(right_i, 0));
            if (left > page.body_size or right > page.body_size) continue;
            const diff = if (left > right) left - right else right - left;
            if (diff < best_diff) {
                best_diff = diff;
                best = s;
            }
        }
        return best;
    }

    fn splitLeaf(self: *Txn, path: *Path, cell: []const u8, at: usize) Error!void {
        const leaf = path.levels[path.len - 1].page;
        var copy: Page = undefined;
        var cells: [max_cells][]const u8 = undefined;
        const n = gatherCells(leaf, &copy, cell, at, &cells);
        // Keys that arrive in order go to the end of a page: leave it full, or every page of the
        // run stays half empty.
        const s = if (at == n - 1) at else chooseSplit(cells[0..n], 0);

        const no = page.pgno(leaf);
        page.initNode(leaf, .leaf, no, self.id);
        for (cells[0..s], 0..) |c, i| if (!page.insertCell(leaf, i, c)) return error.Corrupt;
        const right = try self.newNode(.leaf);
        for (cells[s..n], 0..) |c, i| if (!page.insertCell(right, i, c)) return error.Corrupt;

        // Shortest separator: a prefix of the right's first key above the left's last.
        const lk = page.keyAt(leaf, page.count(leaf) - 1);
        const rk = page.keyAt(right, 0);
        var common: usize = 0;
        while (common < lk.len and common < rk.len and lk[common] == rk[common]) common += 1;
        const sep = rk[0..@min(common + 1, rk.len)];
        try self.insertSeparator(path, path.len - 1, sep, .{ .pgno = page.pgno(right), .txn = self.id });
    }

    /// Add `(sep, child)` to the parent of `path.levels[level]`, splitting upward as needed.
    fn insertSeparator(self: *Txn, path: *Path, level: usize, sep: []const u8, child: Ptr) Error!void {
        var cell_buf: [page.max_cell]u8 = undefined;
        if (level == 0) {
            // The split node was the root: grow the tree by one level.
            const old_root = self.root;
            const root = try self.newNode(.branch);
            _ = page.insertCell(root, 0, page.buildBranchCell(&cell_buf, "", old_root));
            _ = page.insertCell(root, 1, page.buildBranchCell(&cell_buf, sep, child));
            self.root = .{ .pgno = page.pgno(root), .txn = self.id };
            return;
        }
        const parent = path.levels[level - 1].page;
        const at = path.levels[level - 1].idx + 1;
        const cell = page.buildBranchCell(&cell_buf, sep, child);
        if (page.insertCell(parent, at, cell)) return;

        var copy: Page = undefined;
        var cells: [max_cells][]const u8 = undefined;
        const n = gatherCells(parent, &copy, cell, at, &cells);
        // The right half's first key moves up, so the right page holds it as an empty key.
        const s = chooseSplitBranch(cells[0..n]);
        const no = page.pgno(parent);
        page.initNode(parent, .branch, no, self.id);
        for (cells[0..s], 0..) |c, i| if (!page.insertCell(parent, i, c)) return error.Corrupt;
        const right = try self.newNode(.branch);
        const promoted = cellKeyBranch(cells[s]);
        var first_buf: [page.branch_cell_overhead]u8 = undefined;
        const first = page.buildBranchCell(&first_buf, "", cellChildBranch(cells[s]));
        if (!page.insertCell(right, 0, first)) return error.Corrupt;
        for (cells[s + 1 .. n], 1..) |c, i| if (!page.insertCell(right, i, c)) return error.Corrupt;
        try self.insertSeparator(path, level - 1, promoted, .{ .pgno = page.pgno(right), .txn = self.id });
    }

    fn chooseSplitBranch(cells: []const []const u8) usize {
        var total: usize = 0;
        for (cells) |c| total += c.len + 2;
        var left: usize = 0;
        var best: usize = 1;
        var best_diff: usize = std.math.maxInt(usize);
        var s: usize = 1;
        while (s < cells.len) : (s += 1) {
            left += cells[s - 1].len + 2;
            // Right: cells[s] shrinks to an empty-key cell; cells[s+1..] unchanged.
            const right = total - left - cellKeyBranch(cells[s]).len;
            if (left > page.body_size or right > page.body_size) continue;
            const diff = if (left > right) left - right else right - left;
            if (diff < best_diff) {
                best_diff = diff;
                best = s;
            }
        }
        return best;
    }

    fn cellKeyBranch(c: []const u8) []const u8 {
        const klen = std.mem.readInt(u16, c[0..2], .little);
        return c[page.branch_cell_overhead..][0..klen];
    }

    fn cellChildBranch(c: []const u8) Ptr {
        return .{ .pgno = std.mem.readInt(u64, c[2..10], .little), .txn = std.mem.readInt(u64, c[10..18], .little) };
    }

    pub fn deleteRaw(self: *Txn, key: []const u8) Error!bool {
        try self.checkWrite();
        if (key.len == 0) return error.EmptyKey;
        if (key.len > page.max_key) return error.KeyTooLarge;
        // Look first so a miss copies nothing.
        if (try self.getRawNoCopy(key) == false) return false;
        self.deleteInner(key) catch |e| {
            self.failed = true;
            return e;
        };
        return true;
    }

    fn getRawNoCopy(self: *Txn, key: []const u8) Error!bool {
        var ptr = self.root;
        if (ptr.isNone()) return false;
        var depth: usize = 0;
        while (depth < max_depth) : (depth += 1) {
            const p = try self.load(ptr, .tree);
            if (page.kind(p) == .branch) {
                ptr = page.childAt(p, page.searchBranch(p, key));
                continue;
            }
            return page.searchLeaf(p, key).found;
        }
        return error.Corrupt;
    }

    fn deleteInner(self: *Txn, key: []const u8) Error!void {
        self.gen +%= 1;
        var path = try self.touchPath(key);
        const leaf = path.levels[path.len - 1].page;
        const s = page.searchLeaf(leaf, key);
        if (!s.found) return error.Corrupt;
        switch (page.leafValue(leaf, s.index)) {
            .inline_ => {},
            .big => |b| try self.freeOverflow(b.ptr, b.len),
        }
        page.removeCell(leaf, s.index);
        self.entries -|= 1;
        try self.rebalance(&path);
    }

    /// Merge underfull pages on the path into a sibling where the two fit in one page,
    /// then drop single-child roots.
    fn rebalance(self: *Txn, path: *Path) Error!void {
        var level = path.len - 1;
        while (level > 0) : (level -= 1) {
            const node = path.levels[level].page;
            if (page.count(node) > 0 and page.used(node) >= page.body_size / 4) break;
            const parent = path.levels[level - 1].page;
            const ci = path.levels[level - 1].idx;
            const pn = page.count(parent);
            if (pn < 2) continue;
            const li = if (ci + 1 < pn) ci else ci - 1;
            const ri = li + 1;
            const left = if (li == ci) node else try self.touchChild(parent, li);
            const right = if (ri == ci) node else try self.touchChild(parent, ri);
            const is_branch = page.kind(node) == .branch;
            if (page.kind(left) != page.kind(right)) return error.Corrupt;
            const sep = page.keyAt(parent, ri);
            var need = page.used(left) + page.used(right);
            if (is_branch) need += sep.len;
            if (need > page.body_size) break;

            var cell_buf: [page.max_cell]u8 = undefined;
            const rn = page.count(right);
            var i: usize = 0;
            while (i < rn) : (i += 1) {
                const c = if (is_branch and i == 0)
                    page.buildBranchCell(&cell_buf, sep, page.childAt(right, 0))
                else
                    page.cell(right, i);
                if (!page.insertCell(left, page.count(left), c)) return error.Corrupt;
            }
            const right_ptr = page.childAt(parent, ri);
            page.removeCell(parent, ri);
            try self.freePage(right_ptr);
        }
        // Collapse the root while it is a branch with one child or an empty leaf.
        while (!self.root.isNone()) {
            const r = try self.load(self.root, .tree);
            if (page.kind(r) == .branch and page.count(r) == 1) {
                const child = page.childAt(r, 0);
                try self.freePage(self.root);
                self.root = child;
            } else if (page.kind(r) == .leaf and page.count(r) == 0) {
                try self.freePage(self.root);
                self.root = Ptr.none;
            } else break;
        }
    }

    // ---- end of transaction -----------------------------------------------------------

    /// Finish a read transaction (or abort a write transaction).
    pub fn end(self: *Txn) void {
        if (self.writable) return self.abort();
        if (self.done) return;
        self.done = true;
        if (self.db.share) |*sh| if (sh.locks.owned()) sh.unpin(self.id);
        self.db.readers[self.reader_slot].store(reader_free, .seq_cst);
        self.rlocal.deinit(self.alloc());
        self.freeBuffers();
    }

    fn freeBuffers(self: *Txn) void {
        const a = self.alloc();
        self.val_buf.deinit(a);
        self.run_buf.deinit(a);
        if (self.ra) |r| a.destroy(r);
        self.ra = null;
    }

    pub fn abort(self: *Txn) void {
        if (self.done) return;
        if (!self.writable) return self.end();
        // Pages taken from the free set go back; everything else this txn made is dropped.
        self.db.free_ready.appendSlice(self.alloc(), self.taken.items) catch {
            // The next commit would leave these pages out of the freelist for good. (The list
            // had room for them when they were taken, so this is not expected.)
            self.db.poisoned = true;
        };
        self.releaseWrite();
    }

    fn releaseWrite(self: *Txn) void {
        const a = self.alloc();
        var it = self.dirty.valueIterator();
        while (it.next()) |b| self.db.pool.put(a, b.*);
        self.dirty.deinit(a);
        self.freed.deinit(a);
        self.loose.deinit(a);
        self.taken.deinit(a);
        self.freeBuffers();
        self.done = true;
        if (self.db.share) |*sh| if (sh.locks.owned()) sh.dropWriter();
        self.db.writer_active.store(false, .seq_cst);
    }

    pub fn commit(self: *Txn) Error!void {
        if (self.done) return error.TxnClosed;
        if (!self.writable) return self.end();
        if (self.failed) {
            self.abort();
            return error.TxnFailed;
        }
        const db = self.db;
        db.checkProcess() catch |e| {
            self.abort();
            return e;
        };
        if (!self.force and self.dirty.count() == 0 and self.freed.items.len == 0 and
            self.root.pgno == db.meta.root.pgno and self.root.txn == db.meta.root.txn)
        {
            self.abort();
            return;
        }
        self.commitInner() catch |e| {
            // The medium may hold part of this commit; only a reopen can tell which state won.
            db.poisoned = true;
            self.releaseWrite();
            return e;
        };
    }

    fn commitInner(self: *Txn) Error!void {
        const db = self.db;
        const a = self.alloc();

        // 1. The freelist this commit records: every page not reachable from it (§7).
        try self.freed.appendSlice(a, db.free_chain.items);
        if (self.trim) try self.trimTail();
        const tagged = db.share != null;
        var pending_total: usize = 0;
        for (db.free_pending.items) |p| pending_total += p.pages.items.len;
        var n: usize = db.free_ready.items.len + self.loose.items.len + self.freed.items.len + pending_total;
        var chain: std.ArrayList(u64) = .empty;
        defer chain.deinit(a);
        while (true) {
            const held = self.freed.items.len + pending_total;
            const need = if (tagged)
                pagesFor(n - held, page.free_ready_capacity) + pagesFor(held, page.free_aged_capacity)
            else
                pagesFor(n, page.freelist_capacity);
            if (chain.items.len >= need) break;
            if (self.loose.pop()) |p| {
                try chain.append(a, p);
                n -= 1;
            } else if (db.free_ready.pop()) |p| {
                try self.taken.append(a, p);
                try chain.append(a, p);
                n -= 1;
            } else {
                try chain.append(a, try self.extend(1));
            }
        }
        const list = try a.alloc(u64, n);
        defer a.free(list);
        var k: usize = 0;
        for ([_][]const u64{ db.free_ready.items, self.loose.items, self.freed.items }) |src| {
            @memcpy(list[k..][0..src.len], src);
            k += src.len;
        }
        for (db.free_pending.items) |p| {
            @memcpy(list[k..][0..p.pages.items.len], p.pages.items);
            k += p.pages.items.len;
        }
        std.debug.assert(k == n);
        sort.sortU64(list);
        for (list, 0..) |no, i| {
            if (no < 2 or no >= self.page_count or (i > 0 and list[i - 1] == no)) return error.Corrupt;
        }

        // Shared mode keeps apart the pages that others may still be reading, oldest first.
        var aged: std.ArrayList(Aged) = .empty;
        defer aged.deinit(a);
        if (tagged) {
            for (db.free_pending.items) |p| for (p.pages.items) |no| try aged.append(a, .{ .txn = p.txn, .pgno = no });
            for (self.freed.items) |no| try aged.append(a, .{ .txn = self.id, .pgno = no });
            k = db.free_ready.items.len + self.loose.items.len;
            @memcpy(list[0..db.free_ready.items.len], db.free_ready.items);
            @memcpy(list[db.free_ready.items.len..k], self.loose.items);
            sort.sortU64(list[0..k]);
        }

        // 2. Write the freelist chain, then every dirty page, coalescing runs.
        if (db.share) |*sh| if (!mutation.is(.no_inflight_mark)) try sh.write(db.record(db.meta, self.id));
        var w: Writer = .{ .db = db };
        defer w.deinit(a);
        var off: usize = 0;
        var aged_off: usize = 0;
        for (chain.items, 0..) |no, ci| {
            const buf = try db.pool.get(a);
            defer db.pool.put(a, buf);
            @memset(buf, 0);
            page.initHeader(buf, .freelist, no, self.id);
            page.setNext(buf, if (ci + 1 < chain.items.len) chain.items[ci + 1] else 0);
            // In shared mode only list[0..k] is reusable at once; the rest comes from `aged`.
            if (off < k) {
                const cap: usize = if (tagged) page.free_ready_capacity else page.freelist_capacity;
                const take = @min(cap, k - off);
                page.setCount(buf, @intCast(take));
                for (list[off..][0..take], 0..) |v, i| page.setFreeAt(buf, i, v);
                if (tagged) page.setFreeTag(buf, page.free_tag_ready);
                off += take;
            } else {
                const take = @min(page.free_aged_capacity, aged.items.len - aged_off);
                page.setCount(buf, @intCast(take));
                for (aged.items[aged_off..][0..take], 0..) |x, i| {
                    page.setFreeAt(buf, i, x.pgno);
                    page.setFreeAge(buf, i, std.math.lossyCast(u32, self.id - x.txn));
                }
                page.setFreeTag(buf, page.free_tag_aged);
                aged_off += take;
            }
            page.seal(buf);
            try w.add(a, no, buf);
        }
        try w.flush(a);

        const nos = try a.alloc(u64, self.dirty.count());
        defer a.free(nos);
        var it = self.dirty.keyIterator();
        var di: usize = 0;
        while (it.next()) |no| : (di += 1) nos[di] = no.*;
        sort.sortU64(nos);
        for (nos) |no| {
            const buf = self.dirty.get(no).?;
            page.seal(buf);
            try w.add(a, no, buf);
        }
        try w.flush(a);

        // 3. The new metapage in the other slot, then the one sync.
        const m: Meta = .{
            .txn = self.id,
            .root = self.root,
            .free = if (chain.items.len > 0) .{ .pgno = chain.items[0], .txn = self.id } else Ptr.none,
            .free_count = n,
            .page_count = self.page_count,
            .entries = self.entries,
        };
        if (mutation.is(.publish_before_sync)) if (db.share) |*sh| try sh.write(db.record(m, 0));
        try db.writeMetaAndSync(m);
        if (!mutation.is(.publish_before_sync)) if (db.share) |*sh| try sh.write(db.record(m, 0));

        // Durable. Publish, then hand the freed pages to the reuse rules (§7).
        db.publish();
        db.free_chain.clearRetainingCapacity();
        try db.free_chain.appendSlice(a, chain.items);
        try db.free_ready.appendSlice(a, self.loose.items);
        self.loose.clearRetainingCapacity();
        if (self.trim and !mutation.is(.truncate_after_unlock)) self.truncate_failed = !db.truncateToCount();
        try db.free_pending.append(a, .{ .txn = self.id, .pages = self.freed });
        self.freed = .empty;
        // Keep what was just written hot for the next transactions.
        for (nos) |no| {
            const buf = self.dirty.get(no).?;
            if (page.kind(buf) == .branch or page.kind(buf) == .leaf) db.shared.put(.{ .pgno = no, .txn = self.id }, buf);
        }
        self.releaseWrite();
        if (self.trim and mutation.is(.truncate_after_unlock)) self.truncate_failed = !db.truncateToCount();
    }

    /// End the database before the reusable pages at its end, and leave the free set in an
    /// order that hands out the lowest page first.
    fn trimTail(self: *Txn) Error!void {
        const db = self.db;
        const a = self.alloc();
        const ready = &db.free_ready;
        try ready.appendSlice(a, self.loose.items);
        self.loose.clearRetainingCapacity();
        if (mutation.is(.trim_pending_pages)) {
            for (db.free_pending.items) |*p| {
                try ready.appendSlice(a, p.pages.items);
                p.pages.clearRetainingCapacity();
            }
        }
        sort.sortU64(ready.items);
        while (ready.items.len > 0 and ready.items[ready.items.len - 1] == self.page_count - 1) {
            self.page_count -= 1;
            _ = ready.pop();
        }
        std.mem.reverse(u64, ready.items);
    }
};

/// Gathers pages with consecutive pgnos into one write.
const Writer = struct {
    db: *Db,
    buf: std.ArrayList(u8) = .empty,
    start: u64 = 0,
    pages: u64 = 0,

    const max_run = 256;

    fn add(w: *Writer, a: std.mem.Allocator, no: u64, p: *const Page) Error!void {
        if (w.pages > 0 and (no != w.start + w.pages or w.pages == max_run)) try w.flush(a);
        if (w.pages == 0) w.start = no;
        try w.buf.appendSlice(a, p);
        w.pages += 1;
    }

    fn flush(w: *Writer, _: std.mem.Allocator) Error!void {
        if (w.pages == 0) return;
        try w.db.storage.write(w.buf.items, w.start * page.size);
        w.buf.clearRetainingCapacity();
        w.pages = 0;
    }

    fn deinit(w: *Writer, a: std.mem.Allocator) void {
        w.buf.deinit(a);
    }
};

// ---- cursors ------------------------------------------------------------------------

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// Ordered iteration. In a write transaction a cursor survives modifications: it
/// re-seeks from its last key when the tree changed under it.
pub const Cursor = struct {
    txn: *Txn,
    /// Namespace byte the cursor is confined to (null = raw keys).
    ns: ?u8,
    levels: [max_depth]struct { ptr: Ptr, idx: usize, n: usize } = undefined,
    depth: usize = 0,
    positioned: bool = false,
    gen: u64 = 0,
    leaf: Page = undefined,
    key_buf: [page.max_key]u8 = undefined,
    key_len: usize = 0,
    val_buf: std.ArrayList(u8) = .empty,

    pub fn deinit(c: *Cursor) void {
        c.val_buf.deinit(c.txn.alloc());
    }

    pub fn first(c: *Cursor) Error!?Entry {
        if (c.ns) |ns| return c.seekRaw(&.{ns});
        try c.descendEdge(.first);
        return c.current();
    }

    pub fn last(c: *Cursor) Error!?Entry {
        if (c.ns) |ns| {
            if (ns == 0xff) {
                try c.descendEdge(.last);
            } else {
                try c.seekRawNoCheck(&.{ns + 1});
                if (c.positioned) {
                    try c.stepBack();
                } else {
                    try c.descendEdge(.last);
                }
            }
            return c.current();
        }
        try c.descendEdge(.last);
        return c.current();
    }

    /// First entry with key >= `key`.
    pub fn seek(c: *Cursor, key: []const u8) Error!?Entry {
        if (c.ns) |ns| {
            var kb: [page.max_key]u8 = undefined;
            if (key.len > max_user_key) return error.KeyTooLarge;
            kb[0] = ns;
            @memcpy(kb[1..][0..key.len], key);
            return c.seekRaw(kb[0 .. key.len + 1]);
        }
        return c.seekRaw(key);
    }

    pub fn next(c: *Cursor) Error!?Entry {
        if (!c.positioned) return null;
        if (c.gen != c.txn.gen) {
            // Re-find the last key; if it is still there, step past it.
            const k = try c.txn.alloc().dupe(u8, c.key_buf[0..c.key_len]);
            defer c.txn.alloc().free(k);
            try c.seekRawNoCheck(k);
            if (!c.positioned) return null;
            const ck = c.leafKey();
            if (!std.mem.eql(u8, ck, k)) return c.current();
        }
        try c.stepForward();
        return c.current();
    }

    pub fn prev(c: *Cursor) Error!?Entry {
        if (!c.positioned) return null;
        if (c.gen != c.txn.gen) {
            const k = try c.txn.alloc().dupe(u8, c.key_buf[0..c.key_len]);
            defer c.txn.alloc().free(k);
            try c.seekRawNoCheck(k);
            if (!c.positioned) {
                try c.descendEdge(.last);
                return c.current();
            }
        }
        try c.stepBack();
        return c.current();
    }

    fn seekRaw(c: *Cursor, key: []const u8) Error!?Entry {
        try c.seekRawNoCheck(key);
        return c.current();
    }

    /// Position at the first key >= `key` (unpositioned if none).
    fn seekRawNoCheck(c: *Cursor, key: []const u8) Error!void {
        try c.txn.checkOpen();
        c.gen = c.txn.gen;
        c.key_len = 0;
        c.depth = 0;
        c.positioned = false;
        var ptr = c.txn.root;
        if (ptr.isNone()) return;
        while (true) {
            if (c.depth == max_depth) return error.Corrupt;
            const p = try c.txn.load(ptr, .tree);
            const n = page.count(p);
            if (page.kind(p) == .branch) {
                const i = page.searchBranch(p, key);
                c.levels[c.depth] = .{ .ptr = ptr, .idx = i, .n = n };
                c.depth += 1;
                ptr = page.childAt(p, i);
                continue;
            }
            c.leaf = p.*;
            const s = page.searchLeaf(&c.leaf, key);
            c.levels[c.depth] = .{ .ptr = ptr, .idx = s.index, .n = n };
            c.depth += 1;
            c.positioned = true;
            if (s.index >= n) try c.nextLeaf();
            return;
        }
    }

    const Edge = enum { first, last };

    fn descendEdge(c: *Cursor, edge: Edge) Error!void {
        try c.txn.checkOpen();
        c.gen = c.txn.gen;
        c.key_len = 0;
        c.depth = 0;
        c.positioned = false;
        if (c.txn.root.isNone()) return;
        if (!try c.descendFrom(c.txn.root, edge)) try c.nextLeafTo(edge);
    }

    /// Push levels from `start` down to a leaf along the first or last child. False if that
    /// leaf is empty.
    fn descendFrom(c: *Cursor, start: Ptr, edge: Edge) Error!bool {
        var ptr = start;
        while (true) {
            if (c.depth == max_depth) return error.Corrupt;
            const p = try c.txn.load(ptr, .tree);
            const n = page.count(p);
            const i: usize = if (edge == .first) 0 else n -| 1;
            if (page.kind(p) == .branch) {
                c.levels[c.depth] = .{ .ptr = ptr, .idx = i, .n = n };
                c.depth += 1;
                ptr = page.childAt(p, i);
                continue;
            }
            c.leaf = p.*;
            c.levels[c.depth] = .{ .ptr = ptr, .idx = i, .n = n };
            c.depth += 1;
            if (n == 0) return false;
            // Keys that go on in one direction: no damaged tree can lead a cursor in circles.
            const lo = page.keyAt(&c.leaf, 0);
            const hi = page.keyAt(&c.leaf, n - 1);
            if (n > 1 and !std.mem.lessThan(u8, lo, hi)) return error.Corrupt;
            if (c.key_len > 0) {
                const from = c.key_buf[0..c.key_len];
                if (!(if (edge == .first) std.mem.lessThan(u8, from, lo) else std.mem.lessThan(u8, hi, from))) return error.Corrupt;
            }
            c.positioned = true;
            return true;
        }
    }

    fn stepForward(c: *Cursor) Error!void {
        const lv = &c.levels[c.depth - 1];
        lv.idx += 1;
        if (lv.idx >= lv.n) try c.nextLeaf();
    }

    fn stepBack(c: *Cursor) Error!void {
        const lv = &c.levels[c.depth - 1];
        if (lv.idx > 0 and lv.idx <= lv.n) {
            lv.idx -= 1;
            return;
        }
        try c.prevLeaf();
    }

    /// Move to the first entry of the next leaf (unpositioned at the end).
    fn nextLeaf(c: *Cursor) Error!void {
        return c.nextLeafTo(.first);
    }

    fn prevLeaf(c: *Cursor) Error!void {
        return c.nextLeafTo(.last);
    }

    /// The next leaf that has entries, forwards (to its first) or backwards (to its last).
    fn nextLeafTo(c: *Cursor, edge: Edge) Error!void {
        c.positioned = false;
        var empty: u64 = 0;
        var d = c.depth - 1;
        while (d > 0) {
            d -= 1;
            const lv = &c.levels[d];
            if (if (edge == .first) lv.idx + 1 >= lv.n else lv.idx == 0) continue;
            if (edge == .first) lv.idx += 1 else lv.idx -= 1;
            const p = try c.txn.load(lv.ptr, .tree);
            const child = page.childAt(p, lv.idx);
            c.depth = d + 1;
            if (try c.descendFrom(child, edge)) return;
            empty += 1;
            if (empty % 1024 == 0 and empty > @max(try c.txn.db.filePages(), c.txn.page_count)) return error.Corrupt;
            d = c.depth - 1;
        }
    }

    fn leafKey(c: *Cursor) []const u8 {
        return page.keyAt(&c.leaf, c.levels[c.depth - 1].idx);
    }

    /// The entry under the cursor, or null past either end or outside the namespace.
    fn current(c: *Cursor) Error!?Entry {
        if (!c.positioned) return null;
        const i = c.levels[c.depth - 1].idx;
        const k = page.keyAt(&c.leaf, i);
        @memcpy(c.key_buf[0..k.len], k);
        c.key_len = k.len;
        if (c.ns) |ns| {
            if (k.len == 0 or k[0] != ns) {
                c.positioned = false;
                return null;
            }
        }
        const v = switch (page.leafValue(&c.leaf, i)) {
            .inline_ => |x| x,
            .big => |b| try c.txn.readOverflow(b.ptr, b.len, &c.val_buf, true),
        };
        return .{ .key = if (c.ns != null) k[1..] else k, .value = v };
    }
};
