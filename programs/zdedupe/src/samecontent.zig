//! The last check before a copy is removed: is what stays really the same?
//!
//! A scan calls files copies by their hash, and a hash is only as good as the
//! read that fed it. So before a file goes, to the Trash or for good, it is
//! compared with the copy that stays byte for byte, both read plainly from
//! start to end, whatever the scan or any digest said. A file that differs, or
//! that cannot be read, or a copy that cannot be, is a refusal.
//!
//! `run` does this for many pairs on every core: each pair is cut into ranges
//! any worker takes, so one huge file is read by all of them, and a pair is
//! dropped at its first difference. `folder` does it for a whole folder.
//!
//! Nothing here downloads: a cloud placeholder counts as unreadable.

const std = @import("std");
const types = @import("types.zig");
const hasher = @import("hasher.zig");
const filehash = @import("filehash.zig");
const fast_walker = @import("fast_walker.zig");
const walker = @import("walker.zig");
const pstat = @import("pstat.zig");
const libc = @import("sys.zig").c;

const Allocator = std.mem.Allocator;
const Flag = std.atomic.Value(bool);

/// Bytes of one pair a worker compares before it takes more work.
const range_size: u64 = 64 * 1024 * 1024;
/// Bytes read from each side at a time.
const block: usize = 1024 * 1024;

pub const Verdict = enum(u8) {
    /// Every byte of both was read, and they match.
    same,
    differs,
    target_unreadable,
    copy_unreadable,
    /// Stopped before it was decided.
    cancelled,
};

/// Compare `target`, which is to go, with `copy`, which stays.
pub const Check = struct {
    target: []const u8,
    copy: []const u8,
    /// The size both must have.
    size: u64,
    verdict: Verdict = .cancelled,
    /// What the two paths named before the first byte was read.
    target_stat: pstat.Stat = undefined,
    copy_stat: pstat.Stat = undefined,

    /// Both paths still name the files that were compared, unmodified since.
    pub fn stillTrue(self: *const Check) bool {
        return self.verdict == .same and
            unmodified(self.target, &self.target_stat) and unmodified(self.copy, &self.copy_stat);
    }
};

fn unmodified(path: []const u8, was: *const pstat.Stat) bool {
    const st = lstat(path) orelse return false;
    return st.isFile() and sameState(&st, was);
}

fn sameState(a: *const pstat.Stat, b: *const pstat.Stat) bool {
    return a.dev == b.dev and a.ino == b.ino and a.size == b.size and a.mtime_sec == b.mtime_sec and
        a.ctime_sec == b.ctime_sec and a.ctime_nsec == b.ctime_nsec;
}

fn lstat(path: []const u8) ?pstat.Stat {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    return pstat.lstat(z.ptr) catch null;
}

/// Decide every one of `checks`. `cancel` stops the work between two blocks;
/// what was not decided by then is `.cancelled`. `progress`, when set, counts
/// the checks whose target is settled whatever other copy it could be compared
/// with: `.same` and `.target_unreadable`.
pub fn run(gpa: Allocator, checks: []Check, cancel: *const Flag, progress: ?*std.atomic.Value(u64)) !void {
    for (checks) |*check| check.verdict = .cancelled;
    const states = try gpa.alloc(State, checks.len);
    defer gpa.free(states);
    var units: std.ArrayListUnmanaged(Unit) = .empty;
    defer units.deinit(gpa);
    for (checks, states, 0..) |*check, *state, i| {
        state.* = .{};
        if (cancel.load(.acquire)) return;
        const refusal = before(check);
        if (refusal != null or check.size == 0) {
            settle(check, refusal orelse .same, progress);
            continue;
        }
        state.ranges_left = .init((check.size - 1) / range_size + 1);
        var start: u64 = 0;
        while (start < check.size) : (start += range_size) {
            try units.append(gpa, .{ .check = @intCast(i), .start = start, .end = @min(check.size, start + range_size) });
        }
    }
    if (units.items.len == 0) return;

    const cpus = std.Thread.getCpuCount() catch 4;
    const workers = @max(1, @min(cpus, units.items.len));
    const buffers = try gpa.alloc(u8, workers * 2 * block);
    defer gpa.free(buffers);
    const threads = try gpa.alloc(std.Thread, workers);
    defer gpa.free(threads);
    var shared: Shared = .{ .checks = checks, .states = states, .units = units.items, .buffers = buffers, .cancel = cancel, .progress = progress };
    var started: usize = 0;
    for (threads, 0..) |*t, index| {
        t.* = std.Thread.spawn(.{}, Shared.thread, .{ &shared, index }) catch break;
        started += 1;
    }
    if (started == 0) {
        const previous = fast_walker.noMaterializeThisThread();
        defer fast_walker.restoreMaterialize(previous);
        shared.work(0);
    }
    for (threads[0..started]) |t| t.join();
}

/// What can be said without reading: null when the pair has to be compared.
fn before(check: *Check) ?Verdict {
    check.target_stat = lstat(check.target) orelse return .target_unreadable;
    check.copy_stat = lstat(check.copy) orelse return .copy_unreadable;
    if (!check.target_stat.isFile() or check.target_stat.size != check.size) return .differs;
    if (!check.copy_stat.isFile() or check.copy_stat.size != check.size) return .differs;
    if (check.target_stat.dataless) return .target_unreadable;
    if (check.copy_stat.dataless) return .copy_unreadable;
    return null;
}

fn settle(check: *Check, verdict: Verdict, progress: ?*std.atomic.Value(u64)) void {
    check.verdict = verdict;
    if (progress) |p| switch (verdict) {
        .same, .target_unreadable => _ = p.fetchAdd(1, .release),
        else => {},
    };
}

const State = struct {
    /// The first refusal any range met; `.same` while there is none.
    found: std.atomic.Value(Verdict) = .init(.same),
    ranges_left: std.atomic.Value(u64) = .init(0),
};

const Unit = struct { check: u32, start: u64, end: u64 };

const Shared = struct {
    checks: []Check,
    states: []State,
    units: []const Unit,
    /// Two blocks per worker.
    buffers: []u8,
    cancel: *const Flag,
    progress: ?*std.atomic.Value(u64),
    next: std.atomic.Value(usize) = .init(0),

    fn thread(self: *Shared, index: usize) void {
        _ = fast_walker.noMaterializeThisThread();
        self.work(index);
    }

    fn work(self: *Shared, index: usize) void {
        const mine = self.buffers[index * 2 * block ..][0 .. 2 * block];
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.units.len) return;
            const unit = self.units[i];
            const check = &self.checks[unit.check];
            const state = &self.states[unit.check];
            const verdict = self.compareRange(check, state, unit, mine[0..block], mine[block..]);
            if (verdict != .same) _ = state.found.cmpxchgStrong(.same, verdict, .acq_rel, .acquire);
            if (state.ranges_left.fetchSub(1, .acq_rel) == 1) {
                settle(check, state.found.load(.acquire), self.progress);
            }
        }
    }

    fn compareRange(self: *Shared, check: *const Check, state: *State, unit: Unit, a: []u8, b: []u8) Verdict {
        if (self.cancel.load(.acquire)) return .cancelled;
        if (state.found.load(.acquire) != .same) return .same; // decided: nothing to add
        const target = openExact(check.target, &check.target_stat) catch |err| return if (err == error.Changed) .differs else .target_unreadable;
        defer _ = libc.close(target);
        const copy = openExact(check.copy, &check.copy_stat) catch |err| return if (err == error.Changed) .differs else .copy_unreadable;
        defer _ = libc.close(copy);
        var offset = unit.start;
        while (offset < unit.end) {
            if (self.cancel.load(.acquire)) return .cancelled;
            if (state.found.load(.monotonic) != .same) return .same;
            const n: usize = @intCast(@min(block, unit.end - offset));
            const got_a = hasher.preadAll(target, a[0..n], offset) catch return .target_unreadable;
            const got_b = hasher.preadAll(copy, b[0..n], offset) catch return .copy_unreadable;
            if (got_a != n or got_b != n or !std.mem.eql(u8, a[0..n], b[0..n])) return .differs;
            offset += n;
        }
        return .same;
    }
};

/// Open `path` for reading if it is still the file `was` describes.
fn openExact(path: []const u8, was: *const pstat.Stat) error{ Unreadable, Changed }!c_int {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.Unreadable;
    const fd = libc.open(z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true }, @as(libc.mode_t, 0));
    if (fd < 0) return error.Unreadable;
    errdefer _ = libc.close(fd);
    const st = pstat.fstat(fd) catch return error.Unreadable;
    if (!st.isFile() or !sameState(&st, was)) return error.Changed;
    return fd;
}

// ===========================================================================
// Folders
// ===========================================================================

pub const FolderRule = enum {
    /// The same files at the same relative paths, nothing extra on either
    /// side: what a delete with no way back asks for.
    identical,
    /// Every file of the folder is somewhere in the copy, which may hold more:
    /// what a move to the Trash asks for. What a scan leaves out by default
    /// (`types.Config.default_excludes`, tagged cache folders) is not
    /// compared; the results name it as ignored and going with the folder.
    contained,
};

/// Why a folder may not go, and the file that says so (relative path).
pub const FolderFinding = struct {
    why: enum {
        /// The file is in both and differs.
        differs,
        /// Nothing in the copy holds what the file holds.
        missing,
        /// The copy holds a file the folder does not (`.identical` only).
        extra,
        /// The file cannot be read, in the folder or in the copy.
        unreadable,
        /// Part of the folder, or of the copy, cannot be listed.
        unlisted,
    },
    rel: []const u8 = "",
};

/// Whether the folder `target` may go while `copy` stays: null when it may.
/// Both by their real paths. `monitor` cancels.
pub fn folder(gpa: Allocator, arena: Allocator, target: []const u8, copy: []const u8, rule: FolderRule, monitor: *types.Monitor) !?FolderFinding {
    var mine = try list(gpa, target, rule == .contained, monitor);
    defer mine.deinit();
    var theirs = try list(gpa, copy, false, monitor);
    defer theirs.deinit();
    if (monitor.cancelled()) return error.Cancelled;
    if (mine.stats.errors > 0 or theirs.stats.errors > 0) return .{ .why = .unlisted };

    var by_rel: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_rel.deinit(gpa);
    for (theirs.files.items, 0..) |f, i| try by_rel.put(gpa, relative(copy, f.path), i);

    // First against the file at the same place.
    var checks: std.ArrayListUnmanaged(Check) = .empty;
    defer checks.deinit(gpa);
    var elsewhere: std.ArrayListUnmanaged(usize) = .empty;
    defer elsewhere.deinit(gpa);
    var index: std.ArrayListUnmanaged(usize) = .empty; // check -> file of `mine`
    defer index.deinit(gpa);
    for (mine.files.items, 0..) |f, i| {
        const rel = relative(target, f.path);
        if (f.dataless) return .{ .why = .unreadable, .rel = try arena.dupe(u8, rel) };
        const there = by_rel.get(rel);
        if (there != null and theirs.files.items[there.?].size == f.size) {
            try checks.append(gpa, .{ .target = f.path, .copy = theirs.files.items[there.?].path, .size = f.size });
            try index.append(gpa, i);
        } else if (rule == .identical) {
            return .{ .why = if (there != null) .differs else .missing, .rel = try arena.dupe(u8, rel) };
        } else if (f.size > 0) {
            try elsewhere.append(gpa, i);
        }
    }
    // Every file has its counterpart, so more on the other side is extra.
    if (rule == .identical and theirs.files.items.len != mine.files.items.len) {
        var here: std.StringHashMapUnmanaged(void) = .empty;
        defer here.deinit(gpa);
        for (mine.files.items) |f| try here.put(gpa, relative(target, f.path), {});
        for (theirs.files.items) |f| {
            const rel = relative(copy, f.path);
            if (!here.contains(rel)) return .{ .why = .extra, .rel = try arena.dupe(u8, rel) };
        }
    }
    try run(gpa, checks.items, &monitor.cancel_requested, null);
    for (checks.items, index.items) |check, i| switch (check.verdict) {
        .same => {},
        .cancelled => return error.Cancelled,
        .target_unreadable => return unreadableIn(arena, target, check.target),
        .copy_unreadable, .differs => {
            if (rule == .identical) return .{
                .why = if (check.verdict == .differs) .differs else .unreadable,
                .rel = try arena.dupe(u8, relative(target, check.target)),
            };
            try elsewhere.append(gpa, i);
        },
    };
    if (elsewhere.items.len > 0) return foundElsewhere(gpa, arena, target, &mine, &theirs, elsewhere.items, monitor);
    return null;
}

/// Each of `wanted` (files of `mine`) is somewhere in `theirs`. Digests only
/// choose which file to compare it with; the comparison decides.
fn foundElsewhere(
    gpa: Allocator,
    arena: Allocator,
    target: []const u8,
    mine: *const fast_walker.FastWalker,
    theirs: *const fast_walker.FastWalker,
    wanted: []const usize,
    monitor: *types.Monitor,
) !?FolderFinding {
    var sizes: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer sizes.deinit(gpa);
    var items: std.ArrayListUnmanaged(filehash.Item) = .empty;
    defer items.deinit(gpa);
    for (wanted) |i| {
        const f = mine.files.items[i];
        try sizes.put(gpa, f.size, {});
        try items.append(gpa, .{ .path = f.path, .size = f.size });
    }
    for (theirs.files.items) |f| {
        if (!f.dataless and sizes.contains(f.size)) try items.append(gpa, .{ .path = f.path, .size = f.size });
    }
    const threads: u32 = @intCast(std.Thread.getCpuCount() catch 4);
    try filehash.hashAll(gpa, items.items, threads, &monitor.cancel_requested);
    if (monitor.cancelled()) return error.Cancelled;

    var by_digest: std.AutoHashMapUnmanaged(hasher.Hash, []const u8) = .empty;
    defer by_digest.deinit(gpa);
    for (items.items[wanted.len..]) |item| if (item.digest) |d| try by_digest.put(gpa, d, item.path);
    var checks: std.ArrayListUnmanaged(Check) = .empty;
    defer checks.deinit(gpa);
    for (items.items[0..wanted.len]) |item| {
        const digest = item.digest orelse return unreadableIn(arena, target, item.path);
        const there = by_digest.get(digest) orelse
            return .{ .why = .missing, .rel = try arena.dupe(u8, relative(target, item.path)) };
        try checks.append(gpa, .{ .target = item.path, .copy = there, .size = item.size });
    }
    try run(gpa, checks.items, &monitor.cancel_requested, null);
    for (checks.items) |check| switch (check.verdict) {
        .same => {},
        .cancelled => return error.Cancelled,
        .differs => return .{ .why = .differs, .rel = try arena.dupe(u8, relative(target, check.target)) },
        .target_unreadable, .copy_unreadable => return unreadableIn(arena, target, check.target),
    };
    return null;
}

fn unreadableIn(arena: Allocator, root: []const u8, path: []const u8) !?FolderFinding {
    return .{ .why = .unreadable, .rel = try arena.dupe(u8, relative(root, path)) };
}

fn relative(root: []const u8, path: []const u8) []const u8 {
    return walker.Walker.relativePath(root, path);
}

/// Every regular file under `root`, hidden and empty ones and extra hard
/// links included.
fn list(gpa: Allocator, root: []const u8, leave_out_ignored: bool, monitor: *types.Monitor) !fast_walker.FastWalker {
    var fw = fast_walker.FastWalker.init(gpa);
    errdefer fw.deinit();
    fw.setIncludeHidden(true);
    fw.setOneFilesystem(true);
    fw.disableHardLinkDetection();
    fw.setNoMaterialize(true);
    fw.setMonitor(monitor);
    if (leave_out_ignored) {
        fw.setExcludes(&types.Config.default_excludes);
        fw.setExcludeCacheDirs(true);
    }
    try fw.walk(root);
    try fw.finish();
    return fw;
}

/// `rel` lies in something a scan leaves out by default, by name.
pub fn isIgnored(rel: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        for (types.Config.default_excludes) |name| if (std.mem.eql(u8, part, name)) return true;
    }
    return false;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
const Scratch = @import("testing_scratch.zig").Scratch;

test "copies are the same; one byte, a missing file, a folder or a link is not" {
    const gpa = testing.allocator;
    var scratch = try Scratch.init(gpa, "samecontent");
    defer scratch.deinit();
    // Past one block and one byte into the next, differing in the last byte.
    const data = try gpa.alloc(u8, block + 1);
    defer gpa.free(data);
    @memset(data, 'z');
    try scratch.writeFile("a", data);
    try scratch.writeFile("b", data);
    data[block] = 'y';
    try scratch.writeFile("c", data);
    try scratch.writeFile("short", data[0..block]);
    try scratch.makeDir("d");
    const linked = if (scratch.symLink("a", "link")) true else |_| false;

    var paths: [7][]u8 = undefined;
    for (&paths, [_][]const u8{ "a", "b", "c", "short", "d", "link", "none" }) |*p, name| p.* = try scratch.join(name);
    defer for (paths) |p| gpa.free(p);
    const size = data.len;
    var checks = [_]Check{
        .{ .target = paths[0], .copy = paths[1], .size = size },
        .{ .target = paths[0], .copy = paths[2], .size = size },
        .{ .target = paths[0], .copy = paths[3], .size = size },
        .{ .target = paths[4], .copy = paths[1], .size = size },
        .{ .target = if (linked) paths[5] else paths[4], .copy = paths[1], .size = size },
        .{ .target = paths[6], .copy = paths[1], .size = size },
        .{ .target = paths[1], .copy = paths[6], .size = size },
    };
    var stop: Flag = .init(false);
    var settled: std.atomic.Value(u64) = .init(0);
    try run(gpa, &checks, &stop, &settled);
    const want = [_]Verdict{ .same, .differs, .differs, .differs, .differs, .target_unreadable, .copy_unreadable };
    for (want, checks) |w, check| try testing.expectEqual(w, check.verdict);
    try testing.expectEqual(@as(u64, 2), settled.load(.acquire));

    // True until either file is another.
    try testing.expect(checks[0].stillTrue());
    try testing.expect(!checks[1].stillTrue());
    data[block] = 'z';
    data[0] = 'q';
    try scratch.writeFile("b", data);
    try testing.expect(!checks[0].stillTrue());

    // Cancelled: nothing is vouched for.
    stop.store(true, .release);
    try run(gpa, &checks, &stop, null);
    for (checks) |check| try testing.expectEqual(Verdict.cancelled, check.verdict);
}

test "a file that cannot be read is never the same" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    var scratch = try Scratch.init(gpa, "samecontent-perms");
    defer scratch.deinit();
    try scratch.writeFile("a", "same");
    try scratch.writeFile("b", "same");
    const a = try scratch.joinZ("a");
    defer gpa.free(a);
    const b = try scratch.joinZ("b");
    defer gpa.free(b);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(b.ptr, 0));
    var checks = [_]Check{ .{ .target = a, .copy = b, .size = 4 }, .{ .target = b, .copy = a, .size = 4 } };
    const stop: Flag = .init(false);
    try run(gpa, &checks, &stop, null);
    try testing.expectEqual(Verdict.copy_unreadable, checks[0].verdict);
    try testing.expectEqual(Verdict.target_unreadable, checks[1].verdict);
}

test "files macOS keeps compressed are compared by what they hold" {
    if (comptime !Scratch.can_compress) return error.SkipZigTest;
    const gpa = testing.allocator;
    var scratch = try Scratch.init(gpa, "samecontent-compressed");
    defer scratch.deinit();
    const data = try gpa.alloc(u8, 8360);
    defer gpa.free(data);
    @memset(data, 'p');
    try scratch.writeCompressed("a", data);
    try scratch.writeFile("a-plain", data);
    data[8000] = 'q';
    try scratch.writeCompressed("b", data);
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ "a", "a-plain", "b" }) |*p, name| p.* = try scratch.join(name);
    defer for (paths) |p| gpa.free(p);
    var checks = [_]Check{
        .{ .target = paths[0], .copy = paths[1], .size = data.len },
        .{ .target = paths[0], .copy = paths[2], .size = data.len },
    };
    const stop: Flag = .init(false);
    try run(gpa, &checks, &stop, null);
    try testing.expectEqual(Verdict.same, checks[0].verdict);
    try testing.expectEqual(Verdict.differs, checks[1].verdict);
}

test "a folder goes only if the copy holds every file of it" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = try Scratch.init(gpa, "samecontent-folder");
    defer scratch.deinit();
    for ([_][]const u8{ "t", "t/sub", "k", "k/other", "t/node_modules" }) |d| try scratch.makeDir(d);
    try scratch.writeFile("t/one", "first");
    try scratch.writeFile("k/one", "first");
    try scratch.writeFile("t/sub/moved", "elsewhere");
    try scratch.writeFile("k/other/place", "elsewhere");
    try scratch.writeFile("k/more", "only the copy has this");
    try scratch.writeFile("t/node_modules/dep.js", "not in the copy");
    const t = try scratch.join("t");
    defer gpa.free(t);
    const k = try scratch.join("k");
    defer gpa.free(k);
    var monitor: types.Monitor = .{};

    try testing.expectEqual(@as(?FolderFinding, null), try folder(gpa, arena, t, k, .contained, &monitor));
    try testing.expect((try folder(gpa, arena, t, k, .identical, &monitor)) != null);

    // One size, other bytes: at the same place, and nowhere in the copy.
    try scratch.writeFile("t/one", "FIRST");
    const changed = (try folder(gpa, arena, t, k, .contained, &monitor)).?;
    try testing.expect(changed.why == .missing);
    try testing.expectEqualStrings("one", changed.rel);
    try scratch.writeFile("t/one", "first");
    try scratch.writeFile("t/.hidden", "new here");
    const hidden = (try folder(gpa, arena, t, k, .contained, &monitor)).?;
    try testing.expect(hidden.why == .missing);
    try testing.expectEqualStrings(".hidden", hidden.rel);

    monitor.cancel();
    try testing.expectError(error.Cancelled, folder(gpa, arena, t, k, .contained, &monitor));
}

test "ignored names are matched as whole path components" {
    try testing.expect(isIgnored("a/node_modules/b.js"));
    try testing.expect(isIgnored(".DS_Store"));
    try testing.expect(!isIgnored("a/my_node_modules/b.js"));
    try testing.expect(!isIgnored(".git/config"));
}
