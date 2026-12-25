//! A disk for tests that remembers every operation, so a power cut can be replayed at any of
//! them, at any byte of a write, and with unsynced data lost the ways a real disk loses it.
const std = @import("std");
const zlog = @import("zlog");
const Error = zlog.storage.Error;
const Allocator = std.mem.Allocator;

pub const Op = union(enum) {
    create: u64,
    write: struct { id: u64, offset: u64, bytes: []const u8 },
    truncate: struct { id: u64, len: u64 },
    sync: u64,
    sync_names,
    remove: u64,
};

const Bytes = std.ArrayList(u8);
const Files = std.AutoArrayHashMapUnmanaged(u64, Bytes);

pub const SimDisk = struct {
    arena: Allocator,
    files: Files = .empty,
    ops: std.ArrayList(Op) = .empty,
    record: bool = true,
    /// Fail the write that would take the total past this, after writing what fits.
    capacity: u64 = std.math.maxInt(u64),
    fail_sync: bool = false,
    fail_truncate: bool = false,

    pub fn storage(d: *SimDisk) zlog.Storage {
        return .{ .ctx = d, .vtable = &.{
            .list = list,
            .size = size,
            .read = read,
            .create = create,
            .write = write,
            .truncate = truncate,
            .sync = sync,
            .syncNames = syncNames,
            .remove = remove,
        } };
    }

    fn self(ctx: *anyopaque) *SimDisk {
        return @ptrCast(@alignCast(ctx));
    }
    fn log(d: *SimDisk, op: Op) void {
        if (d.record) d.ops.append(d.arena, op) catch @panic("oom");
    }
    fn list(ctx: *anyopaque, out: []u64) Error![]u64 {
        const d = self(ctx);
        if (d.files.count() > out.len) return error.TooManySegments;
        // Newest first: the core must sort for itself.
        const keys = d.files.keys();
        for (keys, 0..) |k, i| out[keys.len - 1 - i] = k;
        return out[0..keys.len];
    }
    fn size(ctx: *anyopaque, id: u64) Error!u64 {
        return (self(ctx).files.get(id) orelse return error.NotFound).items.len;
    }
    fn read(ctx: *anyopaque, id: u64, offset: u64, buf: []u8) Error!usize {
        const f = (self(ctx).files.get(id) orelse return error.NotFound).items;
        if (offset >= f.len) return 0;
        const n = @min(buf.len, f.len - offset);
        @memcpy(buf[0..n], f[offset..][0..n]);
        return n;
    }
    fn create(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        if (d.files.contains(id)) return error.Failed;
        d.log(.{ .create = id });
        d.apply(.{ .create = id });
    }
    fn write(ctx: *anyopaque, id: u64, offset: u64, bytes: []const u8) Error!void {
        const d = self(ctx);
        if (!d.files.contains(id)) return error.NotFound;
        var used: u64 = 0;
        for (d.files.values()) |f| used += f.items.len;
        const grow = (offset + bytes.len) -| d.files.get(id).?.items.len;
        const fits = @min(bytes.len, bytes.len -| ((used + grow) -| d.capacity));
        const kept = d.arena.dupe(u8, bytes[0..fits]) catch @panic("oom");
        const op: Op = .{ .write = .{ .id = id, .offset = offset, .bytes = kept } };
        d.log(op);
        d.apply(op);
        if (fits < bytes.len) return error.NoSpace;
    }
    fn truncate(ctx: *anyopaque, id: u64, len: u64) Error!void {
        const d = self(ctx);
        if (!d.files.contains(id)) return error.NotFound;
        if (d.fail_truncate) return error.Failed;
        d.log(.{ .truncate = .{ .id = id, .len = len } });
        d.apply(.{ .truncate = .{ .id = id, .len = len } });
    }
    fn sync(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        if (!d.files.contains(id)) return error.NotFound;
        if (d.fail_sync) return error.Failed;
        d.log(.{ .sync = id });
    }
    fn syncNames(ctx: *anyopaque) Error!void {
        self(ctx).log(.sync_names);
    }
    fn remove(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        if (!d.files.contains(id)) return error.NotFound;
        d.log(.{ .remove = id });
        d.apply(.{ .remove = id });
    }

    pub fn apply(d: *SimDisk, op: Op) void {
        switch (op) {
            .create => |id| d.files.put(d.arena, id, .empty) catch @panic("oom"),
            .write => |w| {
                const f = d.files.getPtr(w.id).?;
                const need = w.offset + w.bytes.len;
                if (w.bytes.len > 0 and f.items.len < need) setLen(d.arena, f, need);
                @memcpy(f.items[@intCast(@min(w.offset, f.items.len))..][0..w.bytes.len], w.bytes);
            },
            .truncate => |t| setLen(d.arena, d.files.getPtr(t.id).?, t.len),
            .remove => |id| _ = d.files.orderedRemove(id),
            .sync, .sync_names => {},
        }
    }

    fn setLen(a: Allocator, f: *Bytes, len: u64) void {
        const old = f.items.len;
        f.resize(a, @intCast(len)) catch @panic("oom");
        if (len > old) @memset(f.items[old..], 0);
    }

    pub fn copy(d: *const SimDisk, arena: Allocator) SimDisk {
        var c: SimDisk = .{ .arena = arena };
        for (d.files.keys(), d.files.values()) |k, v| {
            var b: Bytes = .empty;
            b.appendSlice(arena, v.items) catch @panic("oom");
            c.files.put(arena, k, b) catch @panic("oom");
        }
        return c;
    }
};

/// The disk after a cut during `ops[n]`, everything before it on the platter; of a write, the
/// first `bytes` bytes.
pub fn cutInOrder(arena: Allocator, ops: []const Op, n: usize, bytes: usize) SimDisk {
    var d: SimDisk = .{ .arena = arena };
    for (ops[0..n]) |op| d.apply(op);
    if (n < ops.len) switch (ops[n]) {
        .write => |w| d.apply(.{ .write = .{ .id = w.id, .offset = w.offset, .bytes = w.bytes[0..@min(bytes, w.bytes.len)] } }),
        else => {},
    };
    return d;
}

const sector = 512;

/// The disk after a cut before `ops[n]` when nothing unsynced can be relied on: each file ends
/// anywhere between its synced and its latest length, each 512-byte sector touched since the last
/// sync holds its old bytes, its new ones, zeros or noise, and each name created or removed since
/// the last sync of names is there or not.
pub fn cutUnsynced(arena: Allocator, ops: []const Op, n: usize, rng: std.Random) SimDisk {
    var now: SimDisk = .{ .arena = arena };
    var safe: Files = .empty;
    var durable_names: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (ops[0..n]) |op| {
        if (op == .create) safe.put(arena, op.create, .empty) catch @panic("oom");
        now.apply(op);
        switch (op) {
            .sync => |id| {
                const s = safe.getPtr(id).?;
                s.clearRetainingCapacity();
                s.appendSlice(arena, now.files.get(id).?.items) catch @panic("oom");
            },
            .sync_names => {
                durable_names.clearRetainingCapacity();
                for (now.files.keys()) |k| durable_names.put(arena, k, {}) catch @panic("oom");
            },
            else => {},
        }
    }
    var out: SimDisk = .{ .arena = arena };
    for (safe.keys(), safe.values()) |id, s| {
        const live = now.files.get(id);
        const exists = if ((live != null) == durable_names.contains(id)) live != null else rng.boolean();
        if (!exists) continue;
        const new: []const u8 = if (live) |l| l.items else s.items;
        const lo = @min(s.items.len, new.len);
        const hi = @max(s.items.len, new.len);
        const len = if (rng.boolean()) new.len else rng.intRangeAtMost(usize, lo, hi);
        var b: Bytes = .empty;
        b.resize(arena, len) catch @panic("oom");
        var at: usize = 0;
        while (at < len) : (at += sector) {
            const end = @min(at + sector, len);
            const kind = rng.uintLessThan(u8, 8);
            for (at..end) |i| {
                const old: ?u8 = if (i < s.items.len) s.items[i] else null;
                const cur: ?u8 = if (i < new.len) new[i] else null;
                if (old != null and cur != null and old.? == cur.?) {
                    b.items[i] = cur.?;
                    continue;
                }
                b.items[i] = switch (kind) {
                    0...3 => cur orelse old orelse 0,
                    4, 5 => old orelse 0,
                    6 => 0,
                    else => rng.int(u8),
                };
            }
        }
        // A sector none of whose bytes changed since the sync is safe; the loop above keeps it.
        out.files.put(arena, id, b) catch @panic("oom");
    }
    return out;
}
