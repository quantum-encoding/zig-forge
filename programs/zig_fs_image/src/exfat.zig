//! exFAT, for reading and writing.
//!
//! The order of the writes is the one that the specification recommends in section 8.1, with a
//! flush between its steps: nothing on the disk ever refers to a cluster that is not written
//! and allocated, and no cluster is let go before what referred to it is gone. An interrupted
//! change can so leave clusters that are allocated and belong to nothing, a chain longer than
//! its file, and entries of a long name without a file. `repair` cleans that up, as fsck does.
//!
//! A file is a set of entries with one checksum, which only means something as a whole. So a
//! set is put where a write of one sector makes it, changes it or removes it.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("exfat_format.zig");
const rd = @import("bytes.zig").rd;
const ceilDiv = @import("bytes.zig").ceilDiv;
const wr = @import("bytes.zig").wr;
const Allocator = std.mem.Allocator;
const Slot = f.Slot;

pub const Geometry = f.Geometry;
pub const Attr = f.Attr;
pub const Time = f.Time;
pub const check = @import("exfat_check.zig").check;
pub const repair = @import("exfat_check.zig").repair;
pub const Report = @import("exfat_check.zig").Report;
pub const mkfs = @import("exfat_mkfs.zig");

/// A directory may have no cluster at all.
pub const empty_dirs = true;

/// What the device writes whole or not at all.
const atom = 512;
const atom_slots = atom / f.slot_size;
/// The longest name needs 19: what this library writes, and can change.
const max_set = 19;
pub const max_depth = 256;

pub const Error = device.Error || names.Error || Allocator.Error || error{
    /// Not an exFAT filesystem, or one that lies about its size.
    NotExfat,
    /// The structure is damaged where it was needed.
    Corrupt,
    NoSpaceLeft,
    /// 256 MiB of entries.
    DirectoryFull,
    FileTooBig,
    NotFound,
    AlreadyExists,
    IsDirectory,
    NotDirectory,
    DirectoryNotEmpty,
    /// The file has the read-only attribute.
    AccessDenied,
    /// The volume was opened read-only.
    ReadOnlyVolume,
    /// The entry has been changed or removed since it was looked up.
    Stale,
    /// The change cannot be made in one step that a power cut either leaves out or keeps.
    /// Nothing was changed. See `Options.unordered`.
    NotAtomic,
    /// The entry has parts of a vendor's own that would get lost.
    Unsupported,
    /// A write failed earlier; what the disk holds is not known any more.
    Broken,
    /// The reader that supplied the contents failed.
    ReadFailed,
};

pub const Options = struct {
    write: bool = false,
    /// Seconds since 1970, for new and changed files. `Volume.now` may be changed at any time.
    now: i64 = 315532800,
    /// Other drivers put the first two entries of a file into two sectors now and then. About two
    /// changes in nine to such a file cannot be made so that each sector alone leaves it whole,
    /// and are refused. With this they are made anyway, and a power cut between the two sectors
    /// loses the file or directory. Files that this library made are never like that.
    unordered: bool = false,
};

/// Where on the disk the slots of a set are. In small clusters they lie in up to three pieces.
const Place = struct {
    pieces: [3]struct { at: u64, n: u32 } = @splat(.{ .at = 0, .n = 0 }),
    /// 0 for the root directory, which has no entry, and for a set that is too long.
    count: u32 = 0,

    pub fn slotAt(p: *const Place, i: u32) u64 {
        var k = i;
        for (p.pieces) |x| {
            if (k < x.n) return x.at + @as(u64, k) * f.slot_size;
            k -= x.n;
        }
        unreachable;
    }
};

/// Where the contents of a file are.
pub const Extent = struct {
    start: u32 = 0,
    /// One cluster after the other, without links in the FAT.
    contiguous: bool = false,
    size: u64 = 0,
    /// From here on there are zeros, whatever the disk says.
    valid: u64 = 0,

    fn of(stream: *const Slot) Extent {
        return .{
            .start = rd(u32, stream, 20),
            .contiguous = stream[1] & f.contiguous != 0,
            .size = rd(u64, stream, 24),
            .valid = rd(u64, stream, 8),
        };
    }

    fn put(x: Extent, stream: *Slot) void {
        stream[1] = f.can_allocate | @as(u8, if (x.contiguous) f.contiguous else 0);
        wr(u32, stream, 20, x.start);
        wr(u64, stream, 24, x.size);
        wr(u64, stream, 8, x.valid);
        wr(u16, stream, 6, 0);
        wr(u32, stream, 16, 0);
    }
};

/// A directory.
pub const Dir = struct {
    start: u32,
    place: Place = .{},
    is_root: bool = false,

    /// The same for two that are one directory.
    pub fn id(d: Dir) u64 {
        return d.start;
    }

    /// Its own entry stands for it; the root has none.
    fn key(d: *const Dir) u64 {
        return d.place.pieces[0].at;
    }
};

/// A file or directory that was found. It is a copy: after another change to the same file it
/// has to be looked up again, and `error.Stale` tells when that was forgotten.
pub const Node = struct {
    dir: Dir,
    first: u32,
    count: u32,
    place: Place,
    raw: [2]Slot,
    start: u32,
    contiguous: bool,
    size: u64,
    valid: u64,
    name_buf: [names.max_bytes]u8,
    name_len: u16,
    /// Where the last read ended: the cluster with this number in the file is `at`.
    index: u32 = 0,
    at: u32 = 0,

    pub fn name(n: *const Node) []const u8 {
        return n.name_buf[0..n.name_len];
    }
    pub fn attributes(n: *const Node) u8 {
        return n.raw[0][4] & (Attr.settable | Attr.directory);
    }
    pub fn isDir(n: *const Node) bool {
        return n.raw[0][4] & Attr.directory != 0;
    }
    pub fn asDir(n: *const Node) Error!Dir {
        if (!n.isDir()) return error.NotDirectory;
        return .{ .start = n.start, .place = n.place };
    }
    pub fn modified(n: *const Node) Time {
        return .{ .stamp = rd(u32, &n.raw[0], 12), .fine = n.raw[0][21], .zone = n.raw[0][23] };
    }
    pub fn created(n: *const Node) Time {
        return .{ .stamp = rd(u32, &n.raw[0], 8), .fine = n.raw[0][20], .zone = n.raw[0][22] };
    }
    pub fn accessed(n: *const Node) Time {
        return .{ .stamp = rd(u32, &n.raw[0], 16), .zone = n.raw[0][24] };
    }
    pub fn extent(n: *const Node) Extent {
        return .{ .start = n.start, .contiguous = n.contiguous, .size = n.size, .valid = n.valid };
    }
    fn setExtent(n: *Node, x: Extent) void {
        n.start = x.start;
        n.contiguous = x.contiguous;
        n.size = x.size;
        n.valid = x.valid;
        n.at = 0;
    }
};

/// A directory in memory. Every change goes to the disk first and then here.
const Image = struct {
    key: u64,
    is_root: bool,
    place: Place,
    contiguous: bool,
    clusters: std.ArrayList(u32) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    end: u32 = 0,
    used: u64 = 0,

    fn deinit(m: *Image, gpa: Allocator) void {
        m.clusters.deinit(gpa);
        m.slots.deinit(gpa);
    }
    fn live(m: *const Image) []const Slot {
        return m.slots.items[0..m.end];
    }
    fn isFree(m: *const Image, i: u32) bool {
        return i >= m.end or m.slots.items[i][0] & f.Type.in_use == 0;
    }
};

/// A few sectors of the FAT or of the allocation bitmap.
const Window = struct {
    buf: []u8,
    /// On the disk; `len` 0 for nothing.
    at: u64 = 0,
    len: usize = 0,
    dirty: u8 = 0,
};

pub const Volume = struct {
    gpa: Allocator,
    dev: device.Device,
    geo: Geometry,
    now: i64,
    writable: bool,
    unordered: bool,
    fat: Window,
    map: Window,
    /// The clusters of the allocation bitmap.
    map_clusters: std.ArrayList(u32) = .empty,
    /// The clusters of the up-case table, for the checker.
    upcase_clusters: std.ArrayList(u32) = .empty,
    upcase: *[65536]u16,
    label: names.Units = .{},
    images: [8]?*Image = @splat(null),
    tick: u64 = 0,
    scratch: []u8,
    hint: u32 = 2,
    free: ?u32 = null,
    was_dirty: bool,
    marked: bool = false,
    /// Put every set where one sector has all of it, or at least its first two entries. Other
    /// drivers do not, and a test turns it off to get volumes like theirs.
    tidy: bool = true,
    /// Write the zeros that a file grows by, though the entry could say that they are not there:
    /// Linux 6.1 takes a file like that for shorter than it is. A test turns it off.
    fill: bool = true,
    broken: bool = false,

    pub fn open(gpa: Allocator, dev: device.Device, options: Options) Error!Volume {
        const geo = try Geometry.read(dev);
        const fat_buf = try gpa.alloc(u8, 4096);
        errdefer gpa.free(fat_buf);
        const map_buf = try gpa.alloc(u8, @min(4096, geo.cluster_size));
        errdefer gpa.free(map_buf);
        // Files are written a cluster at a time, but no more than this at once.
        const scratch = try gpa.alloc(u8, @min(geo.cluster_size, 128 << 10));
        errdefer gpa.free(scratch);
        const upcase = try gpa.create([65536]u16);
        errdefer gpa.destroy(upcase);
        var v: Volume = .{
            .gpa = gpa,
            .dev = dev,
            .geo = geo,
            .now = options.now,
            // The second FAT belongs to TexFAT, whose rules for changes are not public.
            .writable = options.write and geo.fats == 1,
            .unordered = options.unordered,
            .fat = .{ .buf = fat_buf },
            .map = .{ .buf = map_buf },
            .upcase = upcase,
            .scratch = scratch,
            .was_dirty = geo.dirty,
        };
        errdefer {
            for (&v.images) |*slot| v.dropSlot(slot);
            v.map_clusters.deinit(gpa);
            v.upcase_clusters.deinit(gpa);
        }
        try v.readRoot();
        return v;
    }

    /// Find the allocation bitmap, the up-case table and the label.
    fn readRoot(v: *Volume) Error!void {
        const m = try v.load(v.root());
        var have_map = false;
        var have_upcase = false;
        for (m.live()) |s| switch (s[0]) {
            f.Type.bitmap => {
                if (s[1] & 1 != v.geo.active or have_map) continue;
                have_map = true;
                const need = (@as(u64, v.geo.clusters) + 7) / 8;
                if (rd(u64, &s, 24) < need) return error.Corrupt;
                try v.gather(&v.map_clusters, .{ .start = rd(u32, &s, 20), .size = need });
            },
            f.Type.upcase => {
                if (have_upcase) return error.Corrupt;
                have_upcase = true;
                const size = rd(u64, &s, 24);
                if (size < 2 or size > 2 * 65536 or size % 2 != 0) return error.Corrupt;
                try v.gather(&v.upcase_clusters, .{ .start = rd(u32, &s, 20), .size = size });
                const bytes = try v.gpa.alloc(u8, @intCast(size));
                defer v.gpa.free(bytes);
                var done: usize = 0;
                for (v.upcase_clusters.items) |c| {
                    const n = @min(bytes.len - done, v.geo.cluster_size);
                    try v.dev.read(v.geo.clusterAt(c), bytes[done..][0..n]);
                    done += n;
                }
                if (f.tableSum(0, bytes) != rd(u32, &s, 4) or !f.unpackUpcase(v.upcase, bytes)) return error.Corrupt;
            },
            f.Type.label => {
                v.label.len = @min(s[1], 11);
                for (v.label.buf[0..v.label.len], 0..) |*c, i| c.* = rd(u16, &s, 2 + i * 2);
            },
            else => {},
        };
        if (!have_map or !have_upcase) return error.Corrupt;
    }

    /// The clusters of something small that has to be whole.
    fn gather(v: *Volume, list: *std.ArrayList(u32), x: Extent) Error!void {
        const want = v.clustersFor(x.size);
        if (want > v.geo.clusters) return error.Corrupt;
        var n = x.start;
        for (0..want) |i| {
            if (!v.geo.valid(n)) return error.Corrupt;
            try list.append(v.gpa, n);
            if (i + 1 == want) break;
            n = if (x.contiguous) n + 1 else try v.follow(n) orelse return error.Corrupt;
        }
    }

    /// Write out what is left and mark the volume clean. After an error this only frees memory:
    /// the disk stays marked as not cleanly unmounted.
    pub fn close(v: *Volume) Error!void {
        defer v.deinit();
        try v.sync();
    }

    /// Without writing anything: as after a power cut.
    pub fn deinit(v: *Volume) void {
        for (&v.images) |*slot| v.dropSlot(slot);
        v.map_clusters.deinit(v.gpa);
        v.upcase_clusters.deinit(v.gpa);
        v.gpa.free(v.fat.buf);
        v.gpa.free(v.map.buf);
        v.gpa.free(v.scratch);
        v.gpa.destroy(v.upcase);
        v.* = undefined;
    }

    /// Everything done so far is on the disk after this, and the volume is marked clean if it
    /// was so before.
    pub fn sync(v: *Volume) Error!void {
        if (!v.marked) return;
        if (v.broken) return error.Broken;
        const used: u64 = v.geo.clusters - try v.freeClusters();
        try v.barrier();
        try v.setState(v.was_dirty, @intCast(used * 100 / v.geo.clusters));
        try v.barrier();
        v.marked = false;
    }

    // --- the device

    pub fn put(v: *Volume, off: u64, buf: []const u8) Error!void {
        std.debug.assert(off % v.geo.sector_size == 0 and buf.len % v.geo.sector_size == 0);
        if (v.broken) return error.Broken;
        v.dev.write(off, buf) catch |e| {
            v.broken = true;
            return e;
        };
    }

    /// Everything written before this is on the disk before anything written after it.
    pub fn barrier(v: *Volume) Error!void {
        try v.flushWindow(&v.fat);
        try v.flushWindow(&v.map);
        if (v.broken) return error.Broken;
        v.dev.flush() catch |e| {
            v.broken = true;
            return e;
        };
    }

    /// Change part of one sector.
    fn patch(v: *Volume, off: u64, bytes: []const u8) Error!void {
        var buf: [4096]u8 = undefined;
        const s = buf[0..v.geo.sector_size];
        const at: usize = @intCast(off % s.len);
        try v.dev.read(off - at, s);
        @memcpy(s[at..][0..bytes.len], bytes);
        try v.put(off - at, s);
    }

    /// Say on the disk that it is in use, before the first change.
    pub fn begin(v: *Volume) Error!void {
        if (!v.writable) return error.ReadOnlyVolume;
        if (v.broken) return error.Broken;
        if (v.marked) return;
        try v.setState(true, 0xff);
        try v.barrier();
        v.marked = true;
    }

    fn setState(v: *Volume, dirty: bool, percent: u8) Error!void {
        var b: [7]u8 = undefined;
        try v.dev.read(106, &b);
        b[0] = b[0] & ~@as(u8, 2) | @as(u8, if (dirty) 2 else 0);
        b[6] = percent;
        try v.patch(106, &b);
    }

    fn flushWindow(v: *Volume, w: *Window) Error!void {
        const ss = v.geo.sector_size;
        while (w.dirty != 0) {
            const i: usize = @ctz(w.dirty);
            try v.put(w.at + i * ss, w.buf[i * ss ..][0..ss]);
            w.dirty &= w.dirty - 1;
        }
    }

    fn seat(v: *Volume, w: *Window, at: u64, len: usize) Error!void {
        if (w.len != 0 and w.at == at) return;
        try v.flushWindow(w);
        w.len = 0;
        try v.dev.read(at, w.buf[0..len]);
        w.at = at;
        w.len = len;
    }

    fn linkAt(v: *Volume, n: u32) Error!usize {
        const off = @as(u64, n) * 4;
        const base = off - off % v.fat.buf.len;
        try v.seat(&v.fat, v.geo.fat_start + v.geo.active * v.geo.fat_len + base, @intCast(@min(v.fat.buf.len, v.geo.fat_len - base)));
        return @intCast(off - base);
    }

    pub fn link(v: *Volume, n: u32) Error!u32 {
        std.debug.assert(n < v.geo.entries());
        return rd(u32, v.fat.buf, try v.linkAt(n));
    }

    pub fn setLink(v: *Volume, n: u32, value: u32) Error!void {
        std.debug.assert(n < v.geo.entries());
        const i = try v.linkAt(n);
        wr(u32, v.fat.buf, i, value);
        v.fat.dirty |= @as(u8, 1) << @intCast(i / v.geo.sector_size);
    }

    /// The cluster after `n` in its chain, or null at the end.
    pub fn follow(v: *Volume, n: u32) Error!?u32 {
        const x = try v.link(n);
        if (x == f.eoc) return null;
        return if (v.geo.valid(x)) x else error.Corrupt;
    }

    const Bit = struct { byte: *u8, mask: u8, sector: u3 };

    fn bitAt(v: *Volume, n: u32) Error!Bit {
        std.debug.assert(v.geo.valid(n));
        const off = (n - 2) / 8;
        const in = off % v.geo.cluster_size;
        const base = in - in % @as(u32, @intCast(v.map.buf.len));
        try v.seat(&v.map, v.geo.clusterAt(v.map_clusters.items[off / v.geo.cluster_size]) + base, v.map.buf.len);
        const i = in - base;
        return .{ .byte = &v.map.buf[i], .mask = @as(u8, 1) << @intCast((n - 2) % 8), .sector = @intCast(i / v.geo.sector_size) };
    }

    pub fn isUsed(v: *Volume, n: u32) Error!bool {
        const b = try v.bitAt(n);
        return b.byte.* & b.mask != 0;
    }

    pub fn setUsed(v: *Volume, n: u32, used: bool) Error!void {
        const b = try v.bitAt(n);
        if ((b.byte.* & b.mask != 0) == used) return;
        b.byte.* ^= b.mask;
        v.map.dirty |= @as(u8, 1) << b.sector;
        if (v.free) |*c| c.* = if (used) c.* -| 1 else c.* + 1;
    }

    /// Clusters that are being put together, and that nothing refers to yet.
    const Run = struct { first: u32 = 0, last: u32 = 0, count: u32 = 0, contiguous: bool = true };

    /// A free cluster, the one after `near` if possible.
    fn alloc(v: *Volume, near: u32) Error!u32 {
        if (v.free == 0) return error.NoSpaceLeft;
        const n = n: {
            if (near != 0 and v.geo.valid(near + 1) and !try v.isUsed(near + 1)) break :n near + 1;
            var n = if (v.geo.valid(v.hint)) v.hint else 2;
            var seen: u32 = 0;
            while (seen < v.geo.clusters) {
                const b = try v.bitAt(n);
                const full = b.mask == 1 and b.byte.* == 0xff and v.geo.entries() - n > 8;
                if (!full and b.byte.* & b.mask == 0) break :n n;
                const by: u32 = if (full) 8 else 1;
                seen += by;
                n += by;
                if (n == v.geo.entries()) n = 2;
            }
            return error.NoSpaceLeft;
        };
        try v.setUsed(n, true);
        v.hint = if (n + 1 == v.geo.entries()) 2 else n + 1;
        return n;
    }

    /// One more cluster. Links are only written once the clusters do not lie in a row.
    fn extendRun(v: *Volume, r: *Run) Error!u32 {
        const c = try v.alloc(r.last);
        if (r.count == 0) {
            r.first = c;
        } else {
            if (r.contiguous and c != r.last + 1) {
                for (r.first..r.last) |n| try v.setLink(@intCast(n), @intCast(n + 1));
                r.contiguous = false;
            }
            if (!r.contiguous) {
                try v.setLink(r.last, c);
                try v.setLink(c, f.eoc);
            }
        }
        r.last = c;
        r.count += 1;
        return c;
    }

    fn freeRun(v: *Volume, r: *const Run) void {
        if (v.broken) return;
        v.freeExtent(.{ .start = r.first, .contiguous = r.contiguous, .size = @as(u64, r.count) * v.geo.cluster_size }) catch {};
    }

    /// Nothing on the disk may refer to the clusters any more.
    fn freeExtent(v: *Volume, x: Extent) Error!void {
        // The caller must not take this for a failure of the change that came before.
        errdefer v.broken = true;
        var n = x.start;
        if (x.contiguous) {
            for (0..@min(v.clustersFor(x.size), v.geo.clusters)) |_| {
                if (!v.geo.valid(n)) return;
                try v.setUsed(n, false);
                n += 1;
            }
            return;
        }
        // A chain that runs into itself finds a cluster that is free already, unless the device
        // does not keep what it is given.
        for (0..v.geo.clusters) |_| {
            if (!v.geo.valid(n) or !try v.isUsed(n)) return;
            try v.setUsed(n, false);
            n = try v.link(n);
        }
        if (v.geo.valid(n) and try v.isUsed(n)) return error.Corrupt;
    }

    pub fn freeClusters(v: *Volume) Error!u32 {
        if (v.free) |n| return n;
        var count: u32 = 0;
        for (2..v.geo.entries()) |n| count += @intFromBool(!try v.isUsed(@intCast(n)));
        v.free = count;
        return count;
    }

    // --- directories

    fn dropSlot(v: *Volume, slot: *?*Image) void {
        const m = slot.* orelse return;
        m.deinit(v.gpa);
        v.gpa.destroy(m);
        slot.* = null;
    }

    fn forget(v: *Volume, key: u64) void {
        for (&v.images) |*slot| if (slot.*) |m| if (m.key == key) v.dropSlot(slot);
    }

    pub fn root(v: *const Volume) Dir {
        return .{ .start = v.geo.root_cluster, .is_root = true };
    }

    /// Good until the next call.
    fn load(v: *Volume, dir: Dir) Error!*Image {
        v.tick += 1;
        var oldest: *?*Image = &v.images[0];
        for (&v.images) |*slot| {
            const m = slot.* orelse {
                oldest = slot;
                continue;
            };
            if (m.key == dir.key() and m.is_root == dir.is_root) {
                m.used = v.tick;
                return m;
            }
            if (oldest.*) |o| if (m.used < o.used) {
                oldest = slot;
            };
        }
        const m = try v.gpa.create(Image);
        m.* = .{ .key = dir.key(), .is_root = dir.is_root, .place = dir.place, .contiguous = false, .used = v.tick };
        errdefer {
            m.deinit(v.gpa);
            v.gpa.destroy(m);
        }
        const most: u32 = @intCast(@max(1, f.max_dir_bytes / v.geo.cluster_size));
        if (dir.is_root) {
            var n: ?u32 = dir.start;
            while (n) |c| : (n = try v.follow(c)) {
                if (m.clusters.items.len == @min(most, v.geo.clusters)) return error.Corrupt;
                try m.clusters.append(v.gpa, c);
            }
        } else {
            if (dir.place.count == 0) return error.Unsupported;
            // The entry says how long the directory is, and may have changed since.
            var s: Slot = undefined;
            try v.dev.read(dir.place.slotAt(1), &s);
            const x: Extent = .of(&s);
            if (s[0] != f.Type.stream or (dir.start != 0 and x.start != dir.start)) return error.Stale;
            if (x.size % v.geo.cluster_size != 0 or x.size / v.geo.cluster_size > most) return error.Corrupt;
            m.contiguous = x.contiguous;
            try v.gather(&m.clusters, x);
        }
        const per = v.geo.cluster_size / f.slot_size;
        if (m.clusters.items.len * v.geo.cluster_size > 16 << 20) for (&v.images) |*slot| v.dropSlot(slot);
        try m.slots.ensureTotalCapacityPrecise(v.gpa, m.clusters.items.len * per);
        for (m.clusters.items) |c| try v.dev.read(v.geo.clusterAt(c), std.mem.sliceAsBytes(m.slots.addManyAsSliceAssumeCapacity(per)));
        m.end = for (m.slots.items, 0..) |*s, i| {
            if (s[0] == f.Type.end) break @intCast(i);
        } else @intCast(m.slots.items.len);
        v.dropSlot(oldest);
        oldest.* = m;
        return m;
    }

    fn slotAt(v: *const Volume, m: *const Image, i: u32) u64 {
        const off = @as(u64, i) * f.slot_size;
        return v.geo.clusterAt(m.clusters.items[@intCast(off / v.geo.cluster_size)]) + off % v.geo.cluster_size;
    }

    /// Write the sectors that hold these slots, from memory.
    fn writeSlots(v: *Volume, m: *const Image, first: u32, count: u32) Error!void {
        const per = v.geo.sector_size / f.slot_size;
        var i = first - first % per;
        while (i < first + count) : (i += per)
            try v.put(v.slotAt(m, i), std.mem.sliceAsBytes(m.slots.items[i..][0..per]));
    }

    fn placeOf(v: *const Volume, m: *const Image, first: u32, count: u32) Place {
        var p: Place = .{};
        if (count > max_set) return p;
        const per = v.geo.cluster_size / f.slot_size;
        var i = first;
        for (&p.pieces) |*x| {
            if (i == first + count) break;
            const n = @min(first + count - i, per - i % per);
            x.* = .{ .at = v.slotAt(m, i), .n = n };
            i += n;
        }
        p.count = count;
        return p;
    }

    fn nodeFrom(v: *const Volume, dir: Dir, m: *const Image, found: *const f.Found) Node {
        const x: Extent = .of(&m.slots.items[found.first + 1]);
        var n: Node = .{
            .dir = dir,
            .first = found.first,
            .count = found.count,
            .place = v.placeOf(m, found.first, found.count),
            .raw = m.slots.items[found.first..][0..2].*,
            .start = x.start,
            .contiguous = x.contiguous,
            .size = x.size,
            .valid = x.valid,
            .name_buf = undefined,
            .name_len = undefined,
        };
        n.name_len = @intCast(names.toUtf8(&n.name_buf, found.units.slice()).len);
        return n;
    }

    pub const Iterator = struct {
        v: *Volume,
        dir: Dir,
        slot: u32 = 0,

        /// The directory may be changed meanwhile; what is added may or may not be seen.
        pub fn next(it: *Iterator) Error!?Node {
            const m = try it.v.load(it.dir);
            while (true) switch (f.next(m.live(), it.slot)) {
                .end => return null,
                .broken, .stray, .other => |i| it.slot = i + 1,
                .file => |found| {
                    it.slot = found.first + found.count;
                    return it.v.nodeFrom(it.dir, m, &found);
                },
            };
        }
    };

    pub fn iterate(v: *Volume, dir: Dir) Iterator {
        return .{ .v = v, .dir = dir };
    }

    fn eql(v: *const Volume, a: []const u16, b: []const u16) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (v.upcase[x] != v.upcase[y]) return false;
        return true;
    }

    fn search(v: *Volume, dir: Dir, units: []const u16) Error!?Node {
        const m = try v.load(dir);
        var at: u32 = 0;
        while (true) switch (f.next(m.live(), at)) {
            .end => return null,
            .broken, .stray, .other => |i| at = i + 1,
            .file => |found| {
                if (v.eql(found.units.slice(), units)) return v.nodeFrom(dir, m, &found);
                at = found.first + found.count;
            },
        };
    }

    pub fn find(v: *Volume, dir: Dir, name: []const u8) Error!?Node {
        const u = try names.Units.from(name);
        return v.search(dir, u.slice());
    }

    /// The directory at a path; "" and "/" are the root.
    pub fn openDir(v: *Volume, path: []const u8) Error!Dir {
        var dir = v.root();
        var it = std.mem.tokenizeScalar(u8, path, '/');
        var depth: u32 = 0;
        while (it.next()) |step| : (depth += 1) {
            if (depth == max_depth) return error.NameTooLong;
            const n = try v.find(dir, step) orelse return error.NotFound;
            dir = try n.asDir();
        }
        return dir;
    }

    /// The file or directory at a path that is not the root.
    pub fn lookup(v: *Volume, path: []const u8) Error!Node {
        const p = try names.split(path);
        return try v.find(try v.openDir(p.parent), p.name) orelse error.NotFound;
    }

    // --- reading

    pub fn clustersFor(v: *const Volume, size: u64) u64 {
        return ceilDiv(u64, size, v.geo.cluster_size);
    }

    /// The cluster with number `index` in the file. Remembers where it was.
    fn seek(v: *Volume, n: *Node, index: u32) Error!u32 {
        if (n.contiguous) {
            const c = std.math.add(u32, n.start, index) catch return error.Corrupt;
            return if (n.start >= 2 and v.geo.valid(c)) c else error.Corrupt;
        }
        if (n.at == 0 or index < n.index) {
            if (!v.geo.valid(n.start)) return error.Corrupt;
            n.index = 0;
            n.at = n.start;
        }
        while (n.index < index) {
            n.at = try v.follow(n.at) orelse return error.Corrupt;
            n.index += 1;
        }
        return n.at;
    }

    fn sane(v: *const Volume, n: *const Node) Error!void {
        // More clusters than there are: the chain has to run in a circle.
        if (v.clustersFor(n.size) > v.geo.clusters or n.valid > n.size) return error.Corrupt;
    }

    /// Fills `buf` from `off` on; less only at the end of the file.
    pub fn read(v: *Volume, n: *Node, off: u64, buf: []u8) Error!usize {
        if (n.isDir()) return error.IsDirectory;
        try v.sane(n);
        if (off >= n.size) return 0;
        const len: usize = @intCast(@min(buf.len, n.size - off));
        var done: usize = 0;
        while (done < len) {
            const at = off + done;
            if (at >= n.valid) {
                @memset(buf[done..len], 0);
                break;
            }
            const in = at % v.geo.cluster_size;
            const c = try v.seek(n, @intCast(at / v.geo.cluster_size));
            const part: usize = @intCast(@min(len - done, v.geo.cluster_size - in, n.valid - at));
            try v.dev.read(v.geo.clusterAt(c) + in, buf[done..][0..part]);
            done += part;
        }
        return len;
    }

    // --- changing entries

    fn readSet(v: *Volume, p: *const Place, out: *[max_set]Slot) Error![]Slot {
        if (p.count == 0) return error.Unsupported;
        const set = out[0..p.count];
        for (set, 0..) |*s, i| try v.dev.read(p.slotAt(@intCast(i)), s);
        return set;
    }

    /// The entry is still where it was and still means the same.
    fn fresh(v: *Volume, n: *const Node) Error!void {
        if (n.place.count == 0) return error.Unsupported;
        for (&n.raw, 0..) |*s, i| {
            var now: Slot = undefined;
            try v.dev.read(n.place.slotAt(@intCast(i)), &now);
            if (!std.mem.eql(u8, s, &now)) return error.Stale;
        }
    }

    /// Write one or two slots that follow each other in one sector, there and in every directory
    /// in memory that has them.
    fn writeAt(v: *Volume, at: u64, slots: []const Slot) Error!void {
        const cs = v.geo.cluster_size;
        for (v.images) |maybe| if (maybe) |m| for (m.clusters.items, 0..) |c, k| {
            const base = v.geo.clusterAt(c);
            if (at < base or at >= base + cs) continue;
            const i = k * (cs / f.slot_size) + @as(usize, @intCast((at - base) / f.slot_size));
            @memcpy(m.slots.items[i..][0..slots.len], slots);
        };
        try v.patch(at, std.mem.sliceAsBytes(slots));
    }

    /// Give a set another first and second entry. If they lie in two sectors, the first is
    /// written before the second, and the set is whole after each of the two.
    fn change(v: *Volume, p: *const Place, first: *const Slot, second: *const Slot) Error!void {
        var buf: [max_set]Slot = undefined;
        const set = try v.readSet(p, &buf);
        const a = p.slotAt(0);
        const b = p.slotAt(1);
        set[0] = first.*;
        if (a / atom == b / atom) {
            set[1] = second.*;
            f.seal(set);
            return v.writeAt(a, set[0..2]);
        }
        if (!f.sealBoth(set, second)) {
            if (!v.unordered) return error.NotAtomic;
            set[1] = second.*;
            f.seal(set);
        }
        try v.writeAt(a, set[0..1]);
        try v.barrier();
        try v.writeAt(b, set[1..2]);
    }

    /// Whether `change` will do this, to know before anything else is written.
    fn feasible(v: *Volume, p: *const Place, first: *const Slot, second: *const Slot) Error!void {
        if (v.unordered or p.slotAt(0) / atom == p.slotAt(1) / atom) return;
        var buf: [max_set]Slot = undefined;
        const set = try v.readSet(p, &buf);
        set[0] = first.*;
        if (!f.sealBoth(set, second)) return error.NotAtomic;
    }

    fn stamp(v: *const Volume, s: *Slot, new: bool) void {
        const t: Time = .fromUnix(v.now);
        if (new) {
            wr(u32, s, 8, t.stamp);
            s[20] = t.fine;
            s[22] = t.zone;
        }
        wr(u32, s, 12, t.stamp);
        s[21] = t.fine;
        s[23] = t.zone;
        wr(u32, s, 16, t.stamp);
        s[24] = t.zone;
    }

    /// Give a file other contents: one step for the disk.
    fn setExtent(v: *Volume, n: *Node, x: Extent) Error!void {
        const to = v.withExtent(n, x);
        try v.fresh(n);
        try v.change(&n.place, &to[0], &to[1]);
        for (&n.raw, 0..) |*s, i| try v.dev.read(n.place.slotAt(@intCast(i)), s);
        n.setExtent(x);
    }

    fn withExtent(v: *const Volume, n: *const Node, x: Extent) [2]Slot {
        var to = n.raw;
        to[0][4] |= Attr.archive;
        v.stamp(&to[0], false);
        x.put(&to[1]);
        return to;
    }

    const Set = struct {
        slots: [max_set]Slot,
        count: u32,

        fn slice(s: *const Set) []const Slot {
            return s.slots[0..s.count];
        }
    };

    fn makeSet(v: *const Volume, units: []const u16, like: *const [2]Slot) Set {
        var x: Set = .{ .slots = @splat(@splat(0)), .count = f.slotsFor(units.len) };
        x.slots[0] = like[0];
        x.slots[0][1] = @intCast(x.count - 1);
        x.slots[1] = like[1];
        x.slots[1][3] = @intCast(units.len);
        wr(u16, &x.slots[1], 4, f.nameHash(v.upcase, units));
        for (x.slots[2..x.count]) |*s| s[0] = f.Type.name;
        for (units, 0..) |c, i| wr(u16, &x.slots[2 + i / 15], 2 + i % 15 * 2, c);
        f.seal(x.slots[0..x.count]);
        return x;
    }

    /// One more cluster for a directory.
    fn grow(v: *Volume, m: *Image) Error!void {
        const cs = v.geo.cluster_size;
        const per = cs / f.slot_size;
        if ((m.clusters.items.len + 1) * cs > @max(f.max_dir_bytes, cs)) return error.DirectoryFull;
        try m.clusters.ensureUnusedCapacity(v.gpa, 1);
        try m.slots.ensureUnusedCapacity(v.gpa, per);
        const have = m.clusters.items;
        const last = if (have.len == 0) 0 else have[have.len - 1];
        const c = try v.alloc(last);
        errdefer if (!v.broken) v.setUsed(c, false) catch {};
        try v.zeroCluster(c);
        const contiguous = !m.is_root and (have.len == 0 or (m.contiguous and c == last + 1));
        var entry: [2]Slot = undefined;
        if (!m.is_root) {
            var buf: [max_set]Slot = undefined;
            entry = (try v.readSet(&m.place, &buf))[0..2].*;
            const size = @as(u64, have.len + 1) * cs;
            (Extent{ .start = if (have.len == 0) c else have[0], .contiguous = contiguous, .size = size, .valid = size }).put(&entry[1]);
            try v.feasible(&m.place, &entry[0], &entry[1]);
        }
        if (!contiguous) {
            try v.setLink(c, f.eoc);
            // So far nobody has looked at these links.
            if (m.contiguous) for (have, 1..) |n, i| try v.setLink(n, if (i == have.len) c else have[i]);
        }
        try v.barrier();
        if (!contiguous and !m.contiguous) {
            try v.setLink(last, c);
            errdefer v.broken = true;
            try v.barrier();
        }
        if (!m.is_root) {
            errdefer v.broken = true;
            try v.change(&m.place, &entry[0], &entry[1]);
            try v.barrier();
        }
        m.contiguous = contiguous;
        m.clusters.appendAssumeCapacity(c); // zig-lens-ignore: ASSUME-CAPACITY reserved at the top
        @memset(m.slots.addManyAsSliceAssumeCapacity(per), @splat(0));
    }

    fn zeroCluster(v: *Volume, c: u32) Error!void {
        @memset(v.scratch, 0);
        var at: u32 = 0;
        while (at < v.geo.cluster_size) : (at += @intCast(v.scratch.len)) try v.put(v.geo.clusterAt(c) + at, v.scratch);
    }

    /// Put a set into free slots. It exists from the moment the sector with its first entry is
    /// written, which has all of it unless the name is very long.
    fn addSet(v: *Volume, dir: Dir, x: *const Set) Error!Node {
        const m = try v.load(dir);
        const n = x.count;
        const at = while (true) {
            var run: u32 = 0;
            const here = for (0..m.slots.items.len) |k| {
                const i: u32 = @intCast(k);
                if (v.tidy and n <= atom_slots and i % atom_slots == 0) run = 0;
                run = if (m.isFree(i)) run + 1 else 0;
                // The first two must be together, to be changed together.
                if (run >= n and (!v.tidy or (i + 1 - n) % atom_slots != atom_slots - 1)) break i + 1 - n;
            } else null;
            if (here) |h| break h;
            try v.grow(m);
        };
        try v.clearPast(m, at + n);
        if (at > m.end) {
            // An entry that is not in use, where the directory would end otherwise.
            for (m.slots.items[m.end..at]) |*s| s[0] = f.Type.unused;
            try v.writeSlots(m, m.end, at - m.end);
        }
        const edge = at - at % atom_slots + atom_slots;
        if (at + n > edge) {
            for (edge..at + n) |i| m.slots.items[i] = x.slots[i - at];
            try v.writeSlots(m, edge, at + n - edge);
            try v.barrier();
        }
        const near = @min(edge, at + n);
        for (at..near) |i| m.slots.items[i] = x.slots[i - at];
        try v.writeSlots(m, at, near - at);
        try v.barrier();
        m.end = @max(m.end, at + n);
        return v.nodeAt(dir, at);
    }

    pub fn nodeAt(v: *Volume, dir: Dir, at: u32) Error!Node {
        const m = try v.load(dir);
        return switch (f.next(m.live(), at)) {
            .file => |found| v.nodeFrom(dir, m, &found),
            else => error.Corrupt,
        };
    }

    /// Slots after the end may hold anything. Before the end moves to `end`, take care that it
    /// is one, whichever of the new sectors arrive.
    fn clearPast(v: *Volume, m: *Image, end: u32) Error!void {
        if (end <= m.end) return;
        const upto = @min(end + 1, m.slots.items.len);
        var any = false;
        for (m.slots.items[m.end..upto]) |*s| if (!std.mem.allEqual(u8, s, 0)) {
            s.* = @splat(0);
            any = true;
        };
        if (!any) return;
        try v.writeSlots(m, m.end, @intCast(upto - m.end));
        try v.barrier();
    }

    /// Take a set out of its directory, first entry first. Its clusters are not touched.
    fn dropSet(v: *Volume, n: *const Node) Error!void {
        try v.fresh(n);
        const m = try v.load(n.dir);
        const end = n.first + n.count;
        const near = @min(end, n.first - n.first % atom_slots + atom_slots);
        for (m.slots.items[n.first..near]) |*s| s[0] &= ~@as(u8, f.Type.in_use);
        try v.writeSlots(m, n.first, near - n.first);
        try v.barrier();
        if (near == end) return;
        for (m.slots.items[near..end]) |*s| s[0] &= ~@as(u8, f.Type.in_use);
        try v.writeSlots(m, near, end - near);
    }

    // --- for the checker

    pub fn slotsOf(v: *Volume, dir: Dir) Error![]const Slot {
        return (try v.load(dir)).live();
    }

    /// Mark one slot as unused.
    pub fn eraseSlot(v: *Volume, dir: Dir, slot: u32) Error!void {
        const m = try v.load(dir);
        m.slots.items[slot][0] &= ~@as(u8, f.Type.in_use);
        try v.writeSlots(m, slot, 1);
    }

    pub fn clustersOf(v: *Volume, dir: Dir) Error![]const u32 {
        return (try v.load(dir)).clusters.items;
    }

    // --- changing files

    /// Contents that nothing refers to yet, from `source`.
    fn store(v: *Volume, source: *std.Io.Reader) Error!Extent {
        var r: Run = .{};
        errdefer v.freeRun(&r);
        var size: u64 = 0;
        const cs = v.geo.cluster_size;
        const buf = v.scratch;
        while (true) {
            const n = source.readSliceShort(buf) catch return error.ReadFailed;
            if (n == 0) break;
            const in: u32 = @intCast(size % cs);
            if (in == 0) _ = try v.extendRun(&r);
            // Not what was in memory before.
            const whole = std.mem.alignForward(usize, n, v.geo.sector_size);
            @memset(buf[n..whole], 0);
            try v.put(v.geo.clusterAt(r.last) + in, buf[0..whole]);
            size += n;
            if (n < buf.len) break;
        }
        return .{ .start = r.first, .contiguous = r.contiguous and size != 0, .size = size, .valid = size };
    }

    /// Lets a file be the source of another.
    const FileReader = struct {
        v: *Volume,
        node: *Node,
        off: u64 = 0,
        failed: ?Error = null,
        interface: std.Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const c: *FileReader = @alignCast(@fieldParentPtr("interface", r));
            var buf: [4096]u8 = undefined;
            const n = c.v.read(c.node, c.off, buf[0..limit.minInt(buf.len)]) catch |e| {
                c.failed = e;
                return error.ReadFailed;
            };
            if (n == 0) return error.EndOfStream;
            try w.writeAll(buf[0..n]);
            c.off += n;
            return n;
        }
    };

    fn mayChange(n: *const Node) Error!void {
        if (n.isDir()) return error.IsDirectory;
        if (n.raw[0][4] & Attr.read_only != 0) return error.AccessDenied;
    }

    /// Make a file, or give one that exists new contents. A power cut leaves the old contents
    /// or the new ones, so there has to be room for both.
    pub fn writeFile(v: *Volume, dir: Dir, name: []const u8, source: *std.Io.Reader) Error!Node {
        try v.begin();
        const units = try names.Units.new(name);
        const existing = try v.search(dir, units.slice());
        if (existing) |n| try mayChange(&n);
        const x = try v.store(source);
        errdefer if (!v.broken) v.freeExtent(x) catch {};
        try v.barrier();
        if (existing) |n| {
            var node = n;
            const old = n.extent();
            try v.setExtent(&node, x);
            try v.barrier();
            try v.freeExtent(old);
            return node;
        }
        return v.create(dir, units.slice(), Attr.archive, x);
    }

    fn create(v: *Volume, dir: Dir, units: []const u16, attributes: u8, x: Extent) Error!Node {
        var like: [2]Slot = @splat(@splat(0));
        like[0][0] = f.Type.file;
        like[0][4] = attributes;
        v.stamp(&like[0], true);
        like[1][0] = f.Type.stream;
        x.put(&like[1]);
        const set = v.makeSet(units, &like);
        return v.addSet(dir, &set);
    }

    pub fn makeDir(v: *Volume, dir: Dir, name: []const u8) Error!Node {
        try v.begin();
        const units = try names.Units.new(name);
        if (try v.search(dir, units.slice()) != null) return error.AlreadyExists;
        const c = try v.alloc(0);
        errdefer if (!v.broken) v.setUsed(c, false) catch {};
        try v.zeroCluster(c);
        try v.barrier();
        const size = v.geo.cluster_size;
        return v.create(dir, units.slice(), Attr.directory, .{ .start = c, .contiguous = true, .size = size, .valid = size });
    }

    /// Remove a file, or a directory with nothing in it.
    pub fn remove(v: *Volume, n: *const Node) Error!void {
        try v.begin();
        try v.fresh(n);
        if (n.isDir()) {
            const m = try v.load(try n.asDir());
            var at: u32 = 0;
            while (true) switch (f.next(m.live(), at)) {
                .end => break,
                .file => return error.DirectoryNotEmpty,
                .broken => return error.Corrupt,
                .stray, .other => |i| at = i + 1,
            };
        } else try mayChange(n);
        try v.dropSet(n);
        v.forget(n.place.pieces[0].at);
        try v.freeExtent(n.extent());
    }

    /// Set or clear the attributes in `Attr.settable`, and the time of the last change.
    pub fn setMeta(v: *Volume, n: *Node, attributes: ?u8, modified: ?i64) Error!void {
        try v.begin();
        try v.fresh(n);
        var first = n.raw[0];
        if (attributes) |a| first[4] = (first[4] & ~@as(u8, Attr.settable)) | (a & Attr.settable);
        if (modified) |s| {
            const t: Time = .fromUnix(s);
            wr(u32, &first, 12, t.stamp);
            first[21] = t.fine;
            first[23] = t.zone;
        }
        const second = n.raw[1];
        try v.change(&n.place, &first, &second);
        for (&n.raw, 0..) |*s, i| try v.dev.read(n.place.slotAt(@intCast(i)), s);
    }

    /// Clusters for `size` bytes. What the entry says stays true meanwhile; the result has to be
    /// written there.
    fn extend(v: *Volume, n: *Node, size: u64) Error!Extent {
        const have: u32 = @intCast(v.clustersFor(n.size));
        var x = n.extent();
        x.size = size;
        if (v.clustersFor(size) > v.geo.clusters) return error.NoSpaceLeft;
        const want: u32 = @intCast(v.clustersFor(size));
        if (want <= have) return x;
        if (have == 0) {
            var r: Run = .{};
            errdefer v.freeRun(&r);
            for (0..want) |_| _ = try v.extendRun(&r);
            try v.barrier();
            x.start = r.first;
            x.contiguous = r.contiguous;
            return x;
        }
        const last = try v.seek(n, have - 1);
        // The new ones by themselves, as close to the old ones as they can be.
        var r: Run = .{};
        errdefer v.freeRun(&r);
        v.hint = last + 1;
        for (0..want - have) |_| _ = try v.extendRun(&r);
        if (n.contiguous and r.contiguous and r.first == last + 1) {
            try v.barrier();
            return x;
        }
        if (r.contiguous) {
            for (r.first..r.last) |c| try v.setLink(@intCast(c), @intCast(c + 1));
            try v.setLink(r.last, f.eoc);
            r.contiguous = false;
        }
        if (n.contiguous) {
            // Nobody has looked at the links of the old ones so far.
            for (n.start..last) |c| try v.setLink(@intCast(c), @intCast(c + 1));
            try v.setLink(last, r.first);
            try v.barrier();
            x.contiguous = false;
            return x;
        }
        // Whatever hangs on the old end was not part of the file.
        const rest = try v.follow(last);
        try v.barrier();
        try v.setLink(last, r.first);
        r.count = 0;
        r.first = 0;
        try v.barrier();
        if (rest) |c| try v.freeExtent(.{ .start = c });
        return x;
    }

    /// Undo `extend`, whose result did not get into the entry.
    fn takeBack(v: *Volume, n: *Node, x: Extent) Error!void {
        const have = v.clustersFor(n.size);
        const want = v.clustersFor(x.size);
        if (want == have) return;
        if (have == 0) return v.freeExtent(x);
        const last = try v.seek(n, @intCast(have - 1));
        if (x.contiguous) return v.freeExtent(.{ .start = last + 1, .contiguous = true, .size = (want - have) * v.geo.cluster_size });
        const rest = try v.link(last);
        // The links of a file whose clusters lie in a row mean nothing.
        if (!n.contiguous) {
            try v.setLink(last, f.eoc);
            try v.barrier();
        }
        try v.freeExtent(.{ .start = rest });
    }

    /// Write into a file, past its end too; a gap reads as zeros. What was there is overwritten
    /// in place, so a power cut can leave a mixture of old and new contents.
    pub fn write(v: *Volume, n: *Node, off: u64, bytes: []const u8) Error!void {
        try v.begin();
        try mayChange(n);
        try v.sane(n);
        try v.fresh(n);
        if (bytes.len == 0) return;
        try v.spread(n, off, bytes);
    }

    /// Zeros up to `off`, and then `bytes`.
    fn spread(v: *Volume, n: *Node, off: u64, bytes: []const u8) Error!void {
        const end = std.math.add(u64, off, bytes.len) catch return error.FileTooBig;
        var x = if (end > n.size) try v.extend(n, end) else n.extent();
        const old = n.extent();
        x.valid = @max(old.valid, end);
        const to = v.withExtent(n, x);
        v.feasible(&n.place, &to[0], &to[1]) catch |e| {
            try v.takeBack(n, x);
            return e;
        };
        n.setExtent(x);
        errdefer n.setExtent(old);
        var at = old.valid;
        const none: [4096]u8 = @splat(0);
        // From the valid length on the disk may hold anything.
        while (at < off) at += try v.overwrite(n, at, none[0..@intCast(@min(none.len, off - at))]);
        at = off;
        while (at < end) at += try v.overwrite(n, at, bytes[@intCast(at - off)..]);
        try v.barrier();
        n.setExtent(old);
        try v.setExtent(n, x);
        try v.barrier();
    }

    /// As much of `bytes` as goes into one cluster and one buffer.
    fn overwrite(v: *Volume, n: *Node, at: u64, bytes: []const u8) Error!usize {
        const ss = v.geo.sector_size;
        const in: u32 = @intCast(at % v.geo.cluster_size);
        const c = try v.seek(n, @intCast(at / v.geo.cluster_size));
        const lead = in % ss;
        const len = @min(bytes.len, v.geo.cluster_size - in, v.scratch.len - lead);
        const buf = v.scratch[0..std.mem.alignForward(usize, lead + len, ss)];
        const base = v.geo.clusterAt(c) + in - lead;
        if (len != buf.len) {
            try v.dev.read(base, buf);
        }
        @memcpy(buf[lead..][0..len], bytes[0..len]);
        try v.put(base, buf);
        return len;
    }

    /// Make a file shorter, or longer with zeros.
    pub fn resize(v: *Volume, n: *Node, size: u64) Error!void {
        try v.begin();
        try mayChange(n);
        try v.sane(n);
        try v.fresh(n);
        if (size == n.size) return;
        const old = n.extent();
        if (size > n.size and v.fill) return v.spread(n, size, "");
        if (size > n.size) {
            const x = try v.extend(n, size);
            v.setExtent(n, x) catch |e| {
                if (e == error.NotAtomic) try v.takeBack(n, x);
                return e;
            };
            return v.barrier();
        }
        const keep: u32 = @intCast(v.clustersFor(size));
        const cut = if (!old.contiguous and keep != 0) try v.seek(n, keep - 1) else 0;
        var x = old;
        x.size = size;
        x.valid = @min(size, old.valid);
        if (size == 0) x = .{};
        try v.setExtent(n, x);
        try v.barrier();
        if (size == 0) return v.freeExtent(old);
        if (old.contiguous) return v.freeExtent(.{
            .start = old.start + keep,
            .contiguous = true,
            .size = (v.clustersFor(old.size) - keep) * v.geo.cluster_size,
        });
        const rest = try v.follow(cut) orelse return;
        try v.setLink(cut, f.eoc);
        try v.barrier();
        try v.freeExtent(.{ .start = rest });
    }

    pub const RenameOptions = struct {
        /// Take the place of a file that has the new name already.
        replace: bool = false,
        /// Where a directory cannot be moved in one step, do it in several. A power cut in
        /// between leaves it in two places, which fsck may resolve by removing one.
        unordered: bool = false,
    };

    /// Give a file or directory another name, another parent, or both.
    ///
    /// If the new entry fits next to the old one, one write does it. A file is copied otherwise,
    /// and the copy is complete before the old one goes. A directory cannot be copied: that is
    /// `error.NotAtomic`.
    pub fn rename(v: *Volume, old: *const Node, dir: Dir, name: []const u8, options: RenameOptions) Error!Node {
        try v.begin();
        try v.fresh(old);
        const units = try names.Units.new(name);
        const here = dir.key() == old.dir.key();
        var target = try v.search(dir, units.slice());
        var itself = false;
        if (target) |*t| {
            if (here and t.first == old.first) {
                if (std.mem.eql(u8, t.name(), name)) return old.*;
                itself = true;
                target = null;
            } else {
                if (!options.replace or old.isDir()) return error.AlreadyExists;
                try mayChange(t);
            }
        }
        // Parts that a vendor added have a meaning that is not known here.
        if (old.count != 2 + (ceilDiv(u32, old.raw[1][3], 15))) return error.Unsupported;
        if (old.isDir() and !here) try v.notInside(old, dir);
        var like = old.raw;
        const x = old.extent();
        x.put(&like[1]);
        if (here) if (try v.renameInPlace(old, &v.makeSet(units.slice(), &like), target)) |n| return n;

        if (old.isDir() or itself) {
            if (!options.unordered) return error.NotAtomic;
            const n = try v.addSet(dir, &v.makeSet(units.slice(), &like));
            try v.dropSet(old);
            v.forget(old.place.pieces[0].at);
            return n;
        }

        var from = old.*;
        var r: FileReader = .{ .v = v, .node = &from };
        const c = v.store(&r.interface) catch |e| return r.failed orelse e;
        errdefer if (!v.broken) v.freeExtent(c) catch {};
        try v.barrier();
        c.put(&like[1]);
        const n = if (target) |t| n: {
            var node = t;
            var second = t.raw[1];
            c.put(&second);
            like[0][1] = t.raw[0][1];
            try v.fresh(&node);
            try v.change(&node.place, &like[0], &second);
            try v.barrier();
            try v.freeExtent(t.extent());
            break :n try v.nodeAt(dir, t.first);
        } else try v.addSet(dir, &v.makeSet(units.slice(), &like));
        try v.dropSet(old);
        try v.freeExtent(x);
        return n;
    }

    /// `dir` is not `old`, nor anywhere below it.
    fn notInside(v: *Volume, old: *const Node, dir: Dir) Error!void {
        if (dir.is_root) return;
        if (dir.key() == old.place.pieces[0].at) return error.BadName;
        var w: @import("walk.zig").Walker(@import("exfat.zig")) = try .init(v, try old.asDir());
        defer w.deinit();
        while (try w.next()) |n| if (n.isDir() and n.place.pieces[0].at == dir.key()) return error.BadName;
    }

    /// Put the first entry of the new set into the sector of the old one's, so that one write
    /// removes the one and makes the other. Null if there is no room.
    fn renameInPlace(v: *Volume, old: *const Node, set: *const Set, target: ?Node) Error!?Node {
        const base = old.first - old.first % atom_slots;
        const edge = base + atom_slots;
        if (target) |t| if (t.first < base or t.first >= edge) return null;
        const m = try v.load(old.dir);
        const n = set.count;
        const at: u32 = for (base..edge - 1) |p| {
            if (p + n > m.slots.items.len) continue;
            if (p + n > m.end and (p > m.end or (p + n < m.slots.items.len and m.slots.items[p + n][0] != 0))) continue;
            for (p..p + n) |i| {
                if (m.isFree(@intCast(i))) continue;
                if (i >= edge) break;
                if (i >= old.first and i < old.first + old.count) continue;
                if (target) |t| if (i >= t.first and i < t.first + t.count) continue;
                break;
            } else break @intCast(p);
        } else return null;
        if (at + n > edge) {
            for (edge..at + n) |i| m.slots.items[i] = set.slots[i - at];
            try v.writeSlots(m, edge, at + n - edge);
            try v.barrier();
        }
        const ends = [2]?[2]u32{ .{ old.first, old.first + old.count }, if (target) |t| .{ t.first, t.first + t.count } else null };
        for (ends) |maybe| if (maybe) |e| for (e[0]..@min(e[1], edge)) |i| {
            m.slots.items[i][0] &= ~@as(u8, f.Type.in_use);
        };
        for (at..@min(at + n, edge)) |i| m.slots.items[i] = set.slots[i - at];
        m.end = @max(m.end, at + n);
        try v.writeSlots(m, base, atom_slots);
        try v.barrier();
        // Parts of the old names in the sectors after this one.
        for (ends) |maybe| if (maybe) |e| if (e[1] > edge) {
            for (edge..e[1]) |i| m.slots.items[i][0] &= ~@as(u8, f.Type.in_use);
            try v.writeSlots(m, edge, e[1] - edge);
        };
        v.forget(old.place.pieces[0].at);
        if (target) |t| try v.freeExtent(t.extent());
        return try v.nodeAt(old.dir, at);
    }
};
