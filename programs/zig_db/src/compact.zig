//! `Db.compact`: shorten the file by moving live pages into free ones nearer its start
//! (SPEC §13). Every round is an ordinary copy-on-write transaction.

const std = @import("std");
const page = @import("page.zig");
const Page = page.Page;
const Ptr = page.Ptr;
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const Txn = db_mod.Txn;
const Error = db_mod.Error;
const sort = @import("sort.zig");

pub const Options = struct {
    /// Pages one round may hold in memory (4 KiB each).
    max_pages: u32 = 4096,
    /// How long to wait for another writer before each round.
    wait_ms: u32 = 0,
};

pub const Result = struct {
    /// Pages in the file before and after.
    pages_before: u64,
    pages_after: u64,
    /// Pages copied.
    moved: u64 = 0,
    rounds: u32 = 0,
    /// An open snapshot still needs pages that were moved; run again when it has ended.
    blocked_by_readers: bool = false,
    /// The file could not be truncated: correct, but longer than `pages_after`.
    truncate_failed: bool = false,
};

/// The reusable pages as runs in ascending order, handed out lowest first.
pub const LowPages = struct {
    runs: []Run,
    /// Per run length, the first run that could still hold it: runs only shrink.
    first: [tracked + 1]usize = @splat(0),
    left: u64,
    cut: u64,
    /// Pages left below `cut`; single pages always come from here first.
    left_below: u64,

    const Run = struct { at: u64, len: u64 };
    const tracked = 64;

    /// Takes over `pages` (sorted here).
    fn init(a: std.mem.Allocator, pages: []u64, cut: u64) !LowPages {
        sort.sortU64(pages);
        var n: usize = 0;
        for (pages, 0..) |p, i| n += @intFromBool(i == 0 or p != pages[i - 1] + 1);
        const runs = try a.alloc(Run, n);
        n = 0;
        for (pages, 0..) |p, i| {
            if (i == 0 or p != pages[i - 1] + 1) {
                runs[n] = .{ .at = p, .len = 1 };
                n += 1;
            } else runs[n - 1].len += 1;
        }
        var below: u64 = 0;
        for (pages) |p| below += @intFromBool(p < cut);
        return .{ .runs = runs, .left = pages.len, .cut = cut, .left_below = below };
    }

    /// Index of the lowest run with `k` pages that end at or before `limit`.
    pub fn peek(l: *LowPages, k: u64, limit: u64) ?usize {
        const class: usize = @intCast(@min(k, tracked));
        var i = l.first[class];
        // Below `tracked` a run skipped once is too short for good.
        while (i < l.runs.len and l.runs[i].len < class) i += 1;
        l.first[class] = i;
        while (i < l.runs.len and l.runs[i].len < k) i += 1;
        if (i == l.runs.len or l.runs[i].at + k > limit) return null;
        return i;
    }

    pub fn start(l: *const LowPages, i: usize) u64 {
        return l.runs[i].at;
    }

    pub fn take(l: *LowPages, i: usize, k: u64) u64 {
        const at = l.runs[i].at;
        l.runs[i].at += k;
        l.runs[i].len -= k;
        l.left -= k;
        if (at < l.cut) l.left_below -= @min(k, l.cut - at);
        return at;
    }
};

pub fn compact(db: *Db, o: Options) Error!Result {
    var res: Result = .{ .pages_before = 0, .pages_after = 0 };
    // Values in overflow pages first: single pages would break up the runs they need.
    var kind: Mover.Kind = .runs;
    var idle: u32 = 0;
    var best: u64 = std.math.maxInt(u64);
    while (idle < 4) {
        var t = try db.beginWriteWait(o.wait_ms);
        if (res.rounds == 0) res.pages_before = @max(t.page_count, (db.storage.size() catch 0) / page.size);
        const moved = round(&t, kind, @max(o.max_pages, 64)) catch |e| {
            t.abort();
            return e;
        };
        t.trim = true;
        t.force = true;
        // beginWrite released every page it could; only an open snapshot keeps any back.
        res.blocked_by_readers = db.free_pending.items.len > 0;
        if (moved == 0 and !tailIsFree(db, t.page_count)) {
            // Nothing to commit, but an earlier compact may have died before truncating.
            res.truncate_failed = !db.truncateToCount();
            t.abort();
        } else {
            try t.commit();
            res.truncate_failed = t.truncate_failed;
        }
        res.pages_after = t.page_count;
        idle = if (res.pages_after < best) 0 else idle + 1;
        best = @min(best, res.pages_after);
        res.moved += moved;
        res.rounds += 1;
        kind = if (kind == .runs) .singles else .runs;
    }
    return res;
}

fn tailIsFree(db: *const Db, page_count: u64) bool {
    for (db.free_ready.items) |p| if (p == page_count - 1) return true;
    return false;
}

/// Move what one transaction can. Returns the number of pages moved out of the tail.
fn round(t: *Txn, kind: Mover.Kind, max_pages: u32) Error!u64 {
    const db = t.db;
    const a = db.allocator;
    if (t.root.isNone() or db.free_ready.items.len == 0) return 0;
    const live = t.page_count - @min(t.page_count, db.meta.free_count);
    // Room for the freelist and for the copies of parents a round makes.
    const cut = live + 24 + live / 64;
    if (cut >= t.page_count) return 0;

    var low = try LowPages.init(a, db.free_ready.items, cut);
    defer a.free(low.runs);
    const scratch = try a.alloc(Page, db_mod.max_depth);
    defer a.free(scratch);
    var m: Mover = .{
        .t = t,
        .low = &low,
        .kind = kind,
        .cut = cut,
        .nodes_left = @min(t.page_count, try db.filePages()),
        .max_pages = max_pages,
        .scratch = scratch,
    };
    defer a.free(m.value.allocatedSlice());
    db.free_ready.clearRetainingCapacity();
    t.low = &low;
    defer {
        // What was not used goes back; the list held all of it before, so it fits.
        const back = db.free_ready.allocatedSlice();
        var n: usize = 0;
        for (low.runs) |r| for (0..@intCast(r.len)) |i| {
            back[n] = r.at + i;
            n += 1;
        };
        db.free_ready.items.len = n;
        t.low = null;
    }
    if (!m.fits(1, 0)) return 0;
    _ = try m.node(&t.root, 0);
    return m.moved;
}

const Mover = struct {
    t: *Txn,
    low: *LowPages,
    kind: Kind,
    cut: u64,
    /// Tree pages the walk may still visit: a sound tree has no more than the file.
    nodes_left: u64,
    max_pages: u32,
    moved: u64 = 0,
    /// One page per level: loading a child reuses the parent's buffer.
    scratch: []Page,
    value: std.ArrayList(u8) = .empty,

    const Kind = enum { runs, singles };

    /// Whether `n` more pages can be copied without outgrowing the round, with room below
    /// the cut for them (single pages only) and for copies of the parents.
    fn fits(m: *const Mover, n: u64, depth: usize) bool {
        const parents = depth + 4;
        const below = parents + if (m.kind == .singles) n else 0;
        return m.t.dirty.count() + n + parents <= m.max_pages and m.low.left_below >= below;
    }

    /// Move what is past the cut under `ptr`; true if `ptr` now names a copy.
    fn node(m: *Mover, ptr: *Ptr, depth: usize) Error!bool {
        if (depth >= db_mod.max_depth or m.nodes_left == 0) return error.Corrupt;
        m.nodes_left -= 1;
        const was = ptr.*;
        const p = &m.scratch[depth];
        p.* = (try m.t.load(ptr.*, .tree)).*;
        const n = page.count(p);
        if (page.kind(p) == .branch) {
            for (0..n) |i| {
                var c = page.childAt(p, i);
                if (try m.node(&c, depth + 1)) page.setChildAt(try m.t.touch(ptr), i, c);
            }
        } else if (m.kind == .runs) {
            for (0..n) |i| switch (page.leafValue(p, i)) {
                .inline_ => {},
                .big => |b| if (try m.run(b.ptr, b.len, depth)) |to| page.setBigPtr(try m.t.touch(ptr), i, to),
            };
        }
        if (m.kind == .singles and ptr.txn != m.t.id and ptr.pgno >= m.cut and m.fits(1, depth)) {
            _ = try m.t.touch(ptr);
            m.moved += 1;
        }
        return ptr.pgno != was.pgno or ptr.txn != was.txn;
    }

    /// Copy a value's pages to the lowest run that holds them, if that is lower.
    fn run(m: *Mover, from: Ptr, len: u32, depth: usize) Error!?Ptr {
        const span = db_mod.overflowPages(len);
        if (span == 0 or from.pgno + span <= m.cut or !m.fits(span, depth)) return null;
        const i = m.low.peek(span, from.pgno) orelse return null;
        const bytes = try m.t.readOverflow(from, len, &m.value, false);
        const taken = try m.t.taken.addManyAsSlice(m.t.alloc(), @intCast(span));
        const first = m.low.take(i, span);
        for (taken, 0..) |*p, j| p.* = first + j;
        try m.t.fillOverflow(first, bytes);
        try m.t.freeOverflow(from, len);
        m.moved += span;
        return .{ .pgno = first, .txn = m.t.id };
    }
};

test "compact: runs are handed out lowest first and only when long enough" {
    const a = std.testing.allocator;
    var pages = [_]u64{ 9, 3, 4, 20, 21, 22, 23, 12, 11 };
    var l = try LowPages.init(a, &pages, 12);
    defer a.free(l.runs);
    try std.testing.expectEqual(@as(u64, 4), l.left_below);
    try std.testing.expectEqual(@as(?usize, null), l.peek(3, 22));
    const i = l.peek(3, 23).?;
    try std.testing.expectEqual(@as(u64, 20), l.take(i, 3));
    try std.testing.expectEqual(@as(?usize, null), l.peek(3, 1000));
    try std.testing.expectEqual(@as(u64, 3), l.take(l.peek(2, 1000).?, 2));
    try std.testing.expectEqual(@as(u64, 9), l.take(l.peek(1, 1000).?, 1));
    try std.testing.expectEqual(@as(u64, 11), l.take(l.peek(1, 1000).?, 1));
    try std.testing.expectEqual(@as(u64, 2), l.left);
    try std.testing.expectEqual(@as(u64, 0), l.left_below);
}
