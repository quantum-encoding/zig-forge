//! The multi-process protocol (SPEC §12) over the `Locks` primitives: sessions, the
//! published-commit record, snapshot pins and the writer lock. Knows nothing about pages.

const std = @import("std");
const page = @import("page.zig");
const crc32c = @import("crc32c.zig");
const mutation = @import("mutation.zig");
const locks_mod = @import("locks.zig");
const Locks = locks_mod.Locks;

pub const Error = error{
    Io,
    OutOfMemory,
    /// The database is open exclusively elsewhere, or an opener held the door too long.
    Locked,
    /// The lock file beside this path is not the one the live processes use.
    LockFileMismatch,
    /// The lock file now serves another session: the database file was replaced under us.
    SessionLost,
    TooManyReaders,
};

pub const init_byte: u64 = 1 << 61;
pub const writer_byte: u64 = init_byte + 1;
pub const session_base: u64 = init_byte + (1 << 40);
pub const session_len: u64 = 1 << 40;
pub const pin_base: u64 = 1 << 62;

const open_wait_ns: u64 = 30 * std.time.ns_per_s;

pub const Record = struct {
    nonce: u64,
    seq: u64 = 0,
    /// Id whose pages a writer began writing, or 0.
    inflight: u64 = 0,
    txn: u64,
    root: page.Ptr,
    entries: u64,
    page_count: u64,

    pub const size = 128;
    const max_seq = 1 << 62;
    const magic = std.mem.readInt(u64, "ZIGDBlk1", .little);

    pub fn encode(r: Record) [size]u8 {
        var b: [size]u8 = @splat(0);
        const words = [_]u64{ magic, r.nonce, r.seq, r.inflight, r.txn, r.root.pgno, r.root.txn, r.entries, r.page_count };
        for (words, 0..) |w, i| std.mem.writeInt(u64, b[8 * i ..][0..8], w, .little);
        std.mem.writeInt(u32, b[124..128], crc32c.checksum(b[0..124]), .little);
        return b;
    }

    /// Null unless the bytes are a whole record with sane bounds.
    pub fn decode(b: *const [size]u8) ?Record {
        if (std.mem.readInt(u32, b[124..128], .little) != crc32c.checksum(b[0..124])) return null;
        var w: [9]u64 = undefined;
        for (&w, 0..) |*x, i| x.* = std.mem.readInt(u64, b[8 * i ..][0..8], .little);
        const r: Record = .{
            .nonce = w[1],
            .seq = w[2],
            .inflight = w[3],
            .txn = w[4],
            .root = .{ .pgno = w[5], .txn = w[6] },
            .entries = w[7],
            .page_count = w[8],
        };
        if (w[0] != magic or r.nonce >= session_len or r.seq > max_seq) return null;
        if (r.txn == 0 or r.txn > page.max_txn or r.inflight > page.max_txn) return null;
        if (r.page_count < 2 or r.page_count > page.max_pgno) return null;
        if (!r.root.isNone() and (r.root.pgno < 2 or r.root.pgno >= r.page_count or r.root.txn == 0 or r.root.txn > r.txn)) return null;
        return r;
    }
};

const Pin = struct {
    txn: u64,
    /// Open read transactions of this Db on `txn`. 0: the kernel refused to unlock; the
    /// lock is still held and is retried.
    refs: u32,
};

pub const Share = struct {
    locks: Locks,
    nonce: u64 = 0,
    pins: []Pin = &.{},
    pin_count: usize = 0,
    pin_lock: std.atomic.Value(u32) = .init(0),
    /// Sequence number of the last record this process wrote or read under `WRITER`.
    seq: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, l: Locks, max_readers: usize) Error!Share {
        // Twice the readers: a pin moves to a new commit before the old one is dropped,
        // and refused unlocks may linger.
        return .{ .locks = l, .pins = try allocator.alloc(Pin, 2 * max_readers) };
    }

    pub fn deinit(s: *Share, allocator: std.mem.Allocator) void {
        allocator.free(s.pins);
        s.* = undefined;
    }

    // ---- opening ------------------------------------------------------------------------

    pub fn enterInit(l: Locks) Error!void {
        const start = l.now();
        var wait: u64 = 100 * std.time.ns_per_us;
        while (!try l.lock(init_byte, 1, .exclusive)) {
            if (l.now() -% start > open_wait_ns) return error.Locked;
            l.pause(wait);
            wait = @min(wait * 2, 10 * std.time.ns_per_ms);
        }
    }

    pub fn leaveInit(l: Locks) void {
        l.unlock(init_byte, 1) catch {};
    }

    /// Whether another open file has a session on this database.
    pub fn othersOpen(l: Locks) Error!bool {
        const h = (try l.query(session_base, session_len)) orelse return false;
        if (h.mode == .exclusive) return error.Locked;
        return true;
    }

    pub fn takeExclusive(l: Locks) Error!void {
        if (!try l.lock(session_base, session_len, .exclusive)) return error.Locked;
    }

    /// First process in: start a session with `rec` (its nonce and seq are chosen here).
    pub fn startSession(s: *Share, rec: Record) Error!void {
        s.nonce = try s.locks.random() % session_len;
        var r = rec;
        r.nonce = s.nonce;
        r.seq = 2;
        // Both slots: nothing of an earlier session may remain.
        var both: [locks_mod.state_size]u8 = @splat(0);
        both[0..Record.size].* = r.encode();
        try s.locks.write(0, &both);
        s.seq = r.seq;
        if (!try s.locks.lock(session_base + s.nonce, 1, .shared)) return error.Locked;
    }

    /// Join the session the other processes are in.
    pub fn joinSession(s: *Share) Error!Record {
        const r = (readAny(s.locks) catch |e| return if (e == error.SessionLost) error.LockFileMismatch else e) orelse return error.LockFileMismatch;
        if (!mutation.is(.trust_stale_lock_file) and try s.locks.query(session_base + r.nonce, 1) == null) return error.LockFileMismatch;
        if (!try s.locks.lock(session_base + r.nonce, 1, .shared)) return error.Locked;
        s.nonce = r.nonce;
        return r;
    }

    /// Drop every lock of this open file. Only for the process that opened it.
    pub fn leave(l: Locks) void {
        l.unlock(init_byte, std.math.maxInt(i64) - init_byte) catch {};
    }

    // ---- the record -----------------------------------------------------------------------

    fn half(slot: *const [Record.size]u8) bool {
        return Record.decode(slot) == null and !std.mem.allEqual(u8, slot, 0);
    }

    /// The newest valid record whatever its nonce; null when neither slot is valid.
    pub fn readAny(l: Locks) Error!?Record {
        var b: [locks_mod.state_size]u8 = undefined;
        var tries: u32 = 0;
        // A slot caught half written may be the newest: taking the other would miss commits.
        // One that stays that way belongs to a writer that died.
        while (true) : (tries += 1) {
            try l.read(&b);
            if (tries == 3 or !(half(b[0..Record.size]) or half(b[Record.size..][0..Record.size]))) break;
        }
        const r0 = Record.decode(b[0..Record.size]);
        const r1 = Record.decode(b[Record.size..][0..Record.size]);
        const a = r0 orelse return r1;
        const z = r1 orelse return a;
        if (a.nonce != z.nonce) return error.SessionLost;
        return if (z.seq > a.seq) z else a;
    }

    pub fn read(s: *const Share) Error!Record {
        const r = (try readAny(s.locks)) orelse return error.SessionLost;
        if (r.nonce != s.nonce) return error.SessionLost;
        return r;
    }

    /// Write the next record. Only while holding `WRITER` (or while opening first).
    pub fn write(s: *Share, rec: Record) Error!void {
        var r = rec;
        r.nonce = s.nonce;
        r.seq = s.seq + 1;
        const b = r.encode();
        try s.locks.write((r.seq & 1) * Record.size, &b);
        s.seq = r.seq;
    }

    // ---- the writer lock -------------------------------------------------------------------

    pub fn tryWriter(s: *Share) Error!bool {
        return s.locks.lock(writer_byte, 1, .exclusive);
    }

    pub fn dropWriter(s: *Share) void {
        s.locks.unlock(writer_byte, 1) catch {};
    }

    // ---- pins --------------------------------------------------------------------------------

    fn enter(s: *Share) void {
        while (s.pin_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn exit(s: *Share) void {
        s.pin_lock.store(0, .release);
    }

    /// Keep commit `txn` readable for one read transaction of this Db.
    pub fn pin(s: *Share, txn: u64) Error!void {
        s.enter();
        defer s.exit();
        s.sweep();
        for (s.pins[0..s.pin_count]) |*p| if (p.txn == txn) {
            p.refs += 1;
            return;
        };
        if (s.pin_count == s.pins.len) return error.TooManyReaders;
        if (!try s.locks.lock(pin_base + txn, 1, .shared)) return error.Io;
        s.pins[s.pin_count] = .{ .txn = txn, .refs = 1 };
        s.pin_count += 1;
    }

    pub fn unpin(s: *Share, txn: u64) void {
        s.enter();
        defer s.exit();
        for (s.pins[0..s.pin_count]) |*p| if (p.txn == txn) {
            p.refs -= 1;
            break;
        };
        s.sweep();
    }

    /// Unlock pins nobody uses.
    fn sweep(s: *Share) void {
        var i: usize = 0;
        while (i < s.pin_count) {
            if (s.pins[i].refs == 0) {
                if (s.locks.unlock(pin_base + s.pins[i].txn, 1)) |_| {
                    s.pin_count -= 1;
                    s.pins[i] = s.pins[s.pin_count];
                    continue;
                } else |_| {}
            }
            i += 1;
        }
    }

    /// The oldest commit at or below `current` that any process has pinned, else `current`.
    pub fn oldestPin(s: *Share, current: u64) Error!u64 {
        var hi = current;
        if (!mutation.is(.reuse_reader_pages)) {
            // A lock never conflicts with its own open file: this Db's pins are in memory.
            s.enter();
            defer s.exit();
            for (s.pins[0..s.pin_count]) |p| if (p.refs > 0) {
                hi = @min(hi, p.txn);
            };
        }
        if (mutation.is(.ignore_foreign_pins)) return hi;
        // The kernel reports any one conflicting lock, so narrow until nothing is lower.
        while (hi > 0) {
            const h = (try s.locks.query(pin_base, hi)) orelse break;
            if (h.start < pin_base) return 0;
            const t = h.start - pin_base;
            if (t >= hi) break;
            hi = t;
        }
        return hi;
    }
};

test "share: a record survives the round trip and no single bit flip" {
    const r: Record = .{ .nonce = 77, .seq = 5, .inflight = 9, .txn = 8, .root = .{ .pgno = 4, .txn = 8 }, .entries = 3, .page_count = 12 };
    const b = r.encode();
    try std.testing.expectEqual(r, Record.decode(&b).?);
    var bit: usize = 0;
    while (bit < Record.size * 8) : (bit += 1) {
        var x = b;
        x[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try std.testing.expect(Record.decode(&x) == null);
    }
}

test "share: a well-formed record with hostile fields is refused" {
    const good: Record = .{ .nonce = 1, .txn = 8, .root = .{ .pgno = 4, .txn = 8 }, .entries = 3, .page_count = 12 };
    var bad: [7]Record = @splat(good);
    bad[0].txn = std.math.maxInt(u64);
    bad[1].inflight = std.math.maxInt(u64);
    bad[2].root.pgno = 12;
    bad[3].root.txn = 9;
    bad[4].page_count = std.math.maxInt(u64);
    bad[5].nonce = session_len;
    bad[6].seq = std.math.maxInt(u64);
    for (bad) |r| try std.testing.expect(Record.decode(&r.encode()) == null);
}
