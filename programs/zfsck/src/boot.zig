//! A system's own root, before anything writes to it: check it, repair it if that can be done
//! without asking anybody, and survive the power failing at any moment.
//!
//! There is no second disk for the undo store, so it goes into free blocks of the filesystem
//! itself, and a mark in the first sector, which no ext filesystem uses, says where. While the
//! mark says so, the filesystem is half repaired: whoever comes next puts the old contents back
//! first and starts again. The order, each step flushed before the next:
//!
//!  1. the store's header is cleared, so that nothing old in those blocks counts;
//!  2. the mark names the blocks;
//!  3. `repair.apply` fills the store and only then changes the filesystem;
//!  4. the mark says that it is done, and the blocks are free again.

const std = @import("std");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const f = @import("format.zig");
const fsck = @import("fsck.zig");
const mmp = @import("mmp.zig");
const problem = @import("problem.zig");
const reader = @import("fs.zig");
const repair = @import("repair.zig");
const rd = bytes.rd;
const wr = bytes.wr;
const unit = dev.Overlay.unit;
const Allocator = std.mem.Allocator;

pub const Error = fsck.Error || repair.Error;

pub const Options = struct {
    /// Seconds since 1970; 0 if there is no clock.
    now: u32 = 0,
    /// Repair what costs a file, a name or contents too. For somebody who has seen the list.
    everything: bool = false,
    /// Say what would be done, and write nothing.
    look_only: bool = false,
    /// Check it even if it was unmounted and nothing says that it needs checking.
    always: bool = false,
};

pub const Outcome = enum {
    /// Nothing was wrong and nothing was written.
    clean,
    /// It is right now, and different from what was read before: read it all again.
    repaired,
    /// Something would be lost by repairing it, so somebody has to say yes.
    ask,
    /// There is damage that no repair puts right.
    beyond_repair,
    /// Not enough free blocks in few enough pieces for the undo store.
    no_room,
    /// The first sector holds something else, a boot loader perhaps.
    first_sector,
    /// It was repaired several times within minutes: the disk does not keep what it is told.
    again,
    /// It has multi-mount protection and is not marked as free: another machine may have it.
    in_use,
    /// Only with `look_only`: a repair could go ahead.
    would_repair,

    /// Whether the filesystem may be written to.
    pub fn sound(o: Outcome) bool {
        return o == .clean or o == .repaired;
    }
};

pub const Report = struct {
    outcome: Outcome,
    /// A repair that was cut short was taken back first.
    restored: bool = false,
    /// KiB written.
    written: u64 = 0,
    /// It was checked, and not only seen to have been unmounted.
    checked: bool = false,
};

/// The first sector.
const Mark = struct {
    const magic = "ZFSCKBT1";
    const size = 512;
    const head = 40;
    const max_runs = (size - 4 - head) / 12;
    const State = enum(u32) { half = 1, done = 2, _ };

    state: State,
    time: u64,
    device: u64,
    /// Finished repairs in a row, each within `soon` of the one before.
    repeats: u32,
    runs: Runs,

    const soon = 600;
    const patience = 3;

    fn decode(raw: *const [size]u8) ?Mark {
        if (!std.mem.eql(u8, raw[0..8], magic)) return null;
        if (rd(u32, raw, size - 4) != crc.crc32c(~@as(u32, 0), raw[0 .. size - 4])) return null;
        var m: Mark = .{
            .state = @enumFromInt(rd(u32, raw, 8)),
            .time = rd(u64, raw, 16),
            .device = rd(u64, raw, 24),
            .repeats = rd(u32, raw, 32),
            .runs = .{},
        };
        const n = rd(u32, raw, 12);
        if (n > max_runs) return null;
        for (m.runs.items[0..n], 0..) |*r, i| {
            r.* = .{ .start = rd(u64, raw, head + 12 * i), .len = rd(u32, raw, head + 12 * i + 8) };
            if (r.start > m.device / unit or r.len > m.device / unit - r.start) return null;
        }
        m.runs.len = n;
        return m;
    }

    fn encode(m: *const Mark) [size]u8 {
        var raw: [size]u8 = @splat(0);
        raw[0..8].* = magic.*;
        wr(u32, &raw, 8, @intFromEnum(m.state));
        wr(u32, &raw, 12, @intCast(m.runs.len));
        wr(u64, &raw, 16, m.time);
        wr(u64, &raw, 24, m.device);
        wr(u32, &raw, 32, m.repeats);
        for (m.runs.items[0..m.runs.len], 0..) |r, i| {
            wr(u64, &raw, head + 12 * i, r.start);
            wr(u32, &raw, head + 12 * i + 8, r.len);
        }
        wr(u32, &raw, size - 4, crc.crc32c(~@as(u32, 0), raw[0 .. size - 4]));
        return raw;
    }

    fn write(m: *const Mark, d: dev.Device) dev.Error!void {
        try d.write(0, &m.encode());
        try d.flush();
    }
};

/// Pieces of a device, `unit` bytes to one, in a row.
const Runs = struct {
    const Run = struct { start: u64, len: u32 };
    items: [Mark.max_runs]Run = undefined,
    len: usize = 0,

    fn total(r: *const Runs) u64 {
        var n: u64 = 0;
        for (r.items[0..r.len]) |x| n += x.len;
        return n;
    }

    /// Keep the longest.
    fn offer(r: *Runs, x: Run) void {
        if (r.len < r.items.len) {
            r.items[r.len] = x;
            r.len += 1;
            return;
        }
        var least: usize = 0;
        for (r.items[1..], 1..) |y, i| if (y.len < r.items[least].len) {
            least = i;
        };
        if (x.len > r.items[least].len) r.items[least] = x;
    }
};

/// The undo store: some runs of the device itself.
const Store = struct {
    base: dev.Device,
    runs: Runs,

    fn device(s: *Store) dev.Device {
        return .{ .ptr = s, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = s.runs.total() * unit };
    }

    fn part(s: *const Store, off: u64, len: usize) struct { u64, usize } {
        var left = off;
        for (s.runs.items[0..s.runs.len]) |r| {
            const here = @as(u64, r.len) * unit;
            if (left < here) return .{ r.start * unit + left, @intCast(@min(len, here - left)) };
            left -= here;
        }
        unreachable; // Device checked the bounds
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) dev.Error!void {
        const s: *Store = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const at, const n = s.part(off + pos, buf.len - pos);
            try s.base.read(at, buf[pos..][0..n]);
            pos += n;
        }
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) dev.Error!void {
        const s: *Store = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const at, const n = s.part(off + pos, buf.len - pos);
            try s.base.write(at, buf[pos..][0..n]);
            pos += n;
        }
    }

    fn flush(ptr: *anyopaque) dev.Error!void {
        const s: *Store = @ptrCast(@alignCast(ptr));
        return s.base.flush();
    }
};

/// Whether a repair was cut short here. Until it is taken back, nothing may write.
pub fn halfRepaired(d: dev.Device) dev.Error!bool {
    var raw: [Mark.size]u8 = undefined;
    try d.read(0, &raw);
    const m = Mark.decode(&raw) orelse return false;
    return m.state == .half;
}

/// If a repair was cut short, put back what it changed; whether there was something to put back,
/// or null if none was cut short. An error if somebody wrote to the filesystem since; with
/// `forget`, it is then left as it is and only the mark goes, which wants a full check.
pub fn takeBack(d: dev.Device, forget: bool) Error!?bool {
    var raw: [Mark.size]u8 = undefined;
    try d.read(0, &raw);
    var m = Mark.decode(&raw) orelse return null;
    if (m.state != .half) return null;
    var store: Store = .{ .base = d, .runs = m.runs };
    const restored = if (m.device != d.size) error.WrongDevice else if (repair.undo(d, store.device(), false)) |_| true else |e| e;
    const answer = restored catch |e| switch (e) {
        error.NoUndo => false, // it had not begun
        error.WrongDevice, error.DeviceChanged, error.CorruptUndo => if (forget) false else return e,
        else => return e,
    };
    m.state = .done;
    m.runs.len = 0;
    try m.write(d);
    return answer;
}

/// Leave the filesystem on `d` sound, or as it was. An error means the same as an outcome that
/// is not `sound`: do not write to it.
pub fn run(gpa: Allocator, d: dev.Device, opt: Options, log: *problem.Log) Error!Report {
    var report: Report = .{ .outcome = .clean };
    var first: [unit]u8 = undefined;
    try d.read(0, &first);
    const mark = Mark.decode(first[0..Mark.size]);
    if (opt.look_only and mark != null and mark.?.state == .half) {
        report.outcome = .would_repair;
        return report;
    }
    if (try takeBack(d, opt.everything)) |restored| {
        report.restored = restored;
        report.written = 1;
    }
    if (try mmp.state(d) != .free) {
        report.outcome = .in_use;
        return report;
    }

    if (!opt.always and report.written == 0 and try unmounted(d)) return report;
    report.checked = true;

    var overlay: dev.Overlay = .init(gpa, d);
    defer overlay.deinit();
    const res = try fsck.run(gpa, &overlay, .{ .now = opt.now, .until_clean = true, .replay = true, .free_past_end = true }, log);
    if (!res.clean) {
        report.outcome = .beyond_repair;
        return report;
    }
    // The superblock on the device may have been too damaged to ask.
    var sb: f.Super = undefined;
    try overlay.device().read(f.super_offset, &sb.raw);
    if (try mmp.stateBy(&sb, d) != .free) {
        report.outcome = .in_use;
        return report;
    }
    // Not the filesystem's, but a log that holds the superblock's block has a copy of it.
    try d.read(0, &first);
    try overlay.device().write(0, &first);
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    if (pieces.len == 0) {
        if (report.written != 0) report.outcome = .repaired;
        return report;
    }
    report.outcome = blocked: {
        if (log.grave != 0 and !opt.everything) break :blocked .ask;
        if (mark == null and !bytes.isZero(first[0..Mark.size])) break :blocked .first_sector;
        var repeats: u32 = 0;
        if (mark) |m| if (opt.now != 0 and m.time != 0 and opt.now >= m.time and opt.now - m.time < Mark.soon) {
            // One that was cut short says nothing about the disk.
            repeats = m.repeats +| @intFromBool(m.state == .done);
        };
        if (repeats >= Mark.patience and !opt.everything) break :blocked .again;
        var store: Store = .{ .base = d, .runs = try room(gpa, &overlay, pieces) };
        if (store.runs.total() * unit < repair.storeSize(pieces.len)) break :blocked .no_room;
        if (opt.look_only) break :blocked .would_repair;
        const none: [unit]u8 = @splat(0);
        try store.device().write(0, &none);
        try d.flush();
        var m: Mark = .{ .state = .half, .time = opt.now, .device = d.size, .repeats = repeats, .runs = store.runs };
        try m.write(d);
        try repair.apply(&overlay, pieces, store.device());
        m.state = .done;
        m.runs.len = 0;
        try m.write(d);
        report.written += pieces.len;
        break :blocked .repaired;
    };
    return report;
}

/// Whether the superblock says that whoever wrote last finished, and found nothing wrong.
fn unmounted(d: dev.Device) dev.Error!bool {
    if (d.size < f.super_offset + f.super_size) return false;
    var sb: f.Super = undefined;
    try d.read(f.super_offset, &sb.raw);
    const geo = f.Geometry.parse(&sb.raw) catch return false;
    if (!sb.checksumOk()) return false;
    const state = sb.get(u16, f.S.state);
    return state & (f.state_valid | f.state_error | f.state_orphans) == f.state_valid and
        !geo.hasIncompat(f.Incompat.recover) and !geo.hasRo(f.RoCompat.orphan_present) and
        sb.get(u32, f.S.last_orphan) == 0;
}

/// Free blocks for the undo store: free after the repair and, so that nothing is written over
/// which undoing would bring back, before it as well.
fn room(gpa: Allocator, overlay: *dev.Overlay, pieces: []const u64) Error!Runs {
    var after: reader.Fs = try .open(gpa, overlay.device(), .{});
    defer after.deinit();
    var before: ?reader.Fs = reader.Fs.open(gpa, overlay.base, .{ .ignore_super_csum = true }) catch |e| switch (e) {
        error.OutOfMemory, error.InputOutput => |x| return x,
        else => null, // no superblock: there is no telling what was free
    };
    defer if (before) |*b| b.deinit();
    const geo = &after.geo;
    if (before) |*b| if (b.geo.groups != geo.groups or b.geo.block_size != geo.block_size or b.geo.cluster_ratio != geo.cluster_ratio) {
        b.deinit();
        before = null;
    };
    const now = try after.allocBlock();
    defer gpa.free(now);
    const then = try after.allocBlock();
    defer gpa.free(then);
    const maps = [2][]u8{ now, then };
    const per_block = geo.block_size / unit;
    const need = repair.storeSize(pieces.len) / unit + 1;
    var runs: Runs = .{};
    var next: usize = 0;
    var open: ?Runs.Run = null;
    for (0..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        const known = try freeMap(&after, g, maps[0]) and (before == null or try freeMap(&before.?, g, maps[1]));
        if (before == null) @memset(maps[1], 0);
        const first = geo.clusterOf(geo.groupFirst(g));
        // A last cluster that is only partly inside is left alone.
        const end = @min(geo.clusterOf(geo.groupEnd(g) - 1) + 1, geo.blocks_count / geo.cluster_ratio);
        var k = first;
        while (k < end) : (k += 1) {
            const at = k * geo.cluster_ratio * per_block;
            const len = geo.cluster_ratio * per_block;
            // What the repair writes is in use in one of the maps; that costs nothing to check.
            while (next < pieces.len and pieces[next] < at) next += 1;
            const i: usize = @intCast(k - first);
            const bit = @as(u8, 1) << @intCast(i % 8);
            const free = known and (maps[0][i / 8] | maps[1][i / 8]) & bit == 0 and at != 0 and
                (next == pieces.len or pieces[next] >= at + len);
            if (free) if (open) |*o| {
                if (o.start + o.len == at) {
                    o.len += len;
                    if (o.len < need) continue;
                }
                // Enough in one piece.
                if (o.len >= need) return .{ .items = @splat(o.*), .len = 1 };
                runs.offer(o.*);
                o.* = .{ .start = at, .len = len };
            } else {
                open = .{ .start = at, .len = len };
            };
        }
    }
    if (open) |o| runs.offer(o);
    return runs;
}

/// The block bitmap of a group; false if there is none that says anything.
fn freeMap(fs: *const reader.Fs, group: u32, out: []u8) Error!bool {
    const d = fs.desc(group);
    if (fs.geo.groupCsum() and d.flags() & f.G.block_uninit != 0) return false;
    fs.readBlock(d.blockBitmap(), out) catch |e| switch (e) {
        error.OutOfBounds, error.Corrupt => return false,
        else => return e,
    };
    return true;
}

test "the longest runs are kept" {
    var r: Runs = .{};
    for (0..1000) |i| r.offer(.{ .start = i, .len = @intCast((i * 7) % 1000 + 1) });
    try std.testing.expectEqual(Mark.max_runs, r.len);
    var least: u32 = 1000;
    for (r.items) |x| least = @min(least, x.len);
    try std.testing.expectEqual(1000 - Mark.max_runs + 1, least);
}
