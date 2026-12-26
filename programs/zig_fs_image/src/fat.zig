//! FAT12, FAT16 and FAT32 with long names, for reading and writing.
//!
//! What a power cut leaves: nothing that is on the disk ever refers to a cluster that is not
//! written and allocated, and no cluster is let go before what referred to it is gone.
//! `barrier` marks the points between those steps. An interrupted change can so leave clusters
//! that belong to nothing, a chain longer than its file, parts of a long name without a file,
//! and copies of the FAT that differ. `fat_check.repair` cleans that up, as fsck does.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("fat_format.zig");
const rd = @import("bytes.zig").rd;
const ceilDiv = @import("bytes.zig").ceilDiv;
const wr = @import("bytes.zig").wr;
const Allocator = std.mem.Allocator;
const Slot = f.Slot;

pub const Geometry = f.Geometry;
pub const Kind = f.Kind;
pub const Attr = f.Attr;
pub const Time = f.Time;
pub const check = @import("fat_check.zig").check;
pub const repair = @import("fat_check.zig").repair;
pub const mkfs = @import("fat_mkfs.zig");

pub const empty_dirs = false;

/// What the device writes whole or not at all.
const atom = 512;
const atom_slots = atom / f.slot_size;
const max_dir_bytes = f.max_dir_slots * f.slot_size;
pub const max_file_size = 0xffff_ffff;
/// Path steps, and directories inside each other.
pub const max_depth = 256;

pub const Error = device.Error || names.Error || Allocator.Error || error{
    /// Not a FAT filesystem, or one that lies about its size.
    NotFat,
    /// The structure is damaged where it was needed.
    Corrupt,
    NoSpaceLeft,
    /// 65536 entries, or all those that the root directory of FAT12 and FAT16 has.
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
    NotAtomic,
    /// A write failed earlier; what the disk holds is not known any more.
    Broken,
    /// The reader that supplied the contents failed.
    ReadFailed,
};

pub const Options = struct {
    write: bool = false,
    /// Seconds since 1970, for new and changed files. `Volume.now` may be changed at any time.
    now: i64 = f.Time.first,
};

/// A directory.
pub const Dir = struct {
    /// 0: the root directory of FAT12 and FAT16, which has a place of its own.
    start: u32,

    /// The same for two that are one directory.
    pub fn id(d: Dir) u64 {
        return d.start;
    }

    fn eql(a: Dir, b: Dir) bool {
        return a.start == b.start;
    }
};

/// A file or directory that was found. It is a copy: after another change to the same file it
/// has to be looked up again, and `error.Stale` tells when that was forgotten.
pub const Node = struct {
    dir: Dir,
    first: u32,
    slot: u32,
    raw: Slot,
    start: u32,
    size: u32,
    name_buf: [names.max_bytes]u8,
    name_len: u16,
    /// Where the last read ended: the cluster with this number in the file is `at`.
    index: u32 = 0,
    at: u32 = 0,

    pub fn name(n: *const Node) []const u8 {
        return n.name_buf[0..n.name_len];
    }
    pub fn isDir(n: *const Node) bool {
        return n.raw[11] & Attr.directory != 0;
    }
    pub fn attributes(n: *const Node) u8 {
        return n.raw[11] & (Attr.settable | Attr.directory);
    }
    pub fn asDir(n: *const Node) Error!Dir {
        if (!n.isDir()) return error.NotDirectory;
        // Only ".." may say 0, for the root.
        if (n.start == 0) return error.Corrupt;
        return .{ .start = n.start };
    }
    pub fn modified(n: *const Node) Time {
        return .{ .time = rd(u16, &n.raw, 22), .date = rd(u16, &n.raw, 24) };
    }
    pub fn created(n: *const Node) Time {
        return .{ .fine = n.raw[13], .time = rd(u16, &n.raw, 14), .date = rd(u16, &n.raw, 16) };
    }
    /// A day without a time.
    pub fn accessed(n: *const Node) Time {
        return .{ .date = rd(u16, &n.raw, 18) };
    }
};

/// A directory in memory. Every change goes to the disk first and then here.
const Image = struct {
    start: u32,
    clusters: std.ArrayList(u32) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    /// The first slot that is not in use and has none in use after it.
    end: u32 = 0,
    used: u64 = 0,

    fn deinit(m: *Image, gpa: Allocator) void {
        m.clusters.deinit(gpa);
        m.slots.deinit(gpa);
    }
    fn live(m: *const Image) []const Slot {
        return m.slots.items[0..m.end];
    }
    fn findEnd(m: *Image) void {
        m.end = for (m.slots.items, 0..) |*s, i| {
            if (s[0] == 0) break @intCast(i);
        } else @intCast(m.slots.items.len);
    }
    fn isFree(m: *const Image, i: u32) bool {
        return i >= m.end or m.slots.items[i][0] == 0xe5;
    }
};

pub const Volume = struct {
    gpa: Allocator,
    dev: device.Device,
    geo: Geometry,
    now: i64,
    writable: bool,
    /// Part of the FAT; all of it for FAT12, whose entries cross every boundary.
    win: []u8,
    win_at: u64 = 0,
    win_len: usize = 0,
    /// One bit for each sector of `win`.
    win_dirty: u32 = 0,
    images: [8]?*Image = @splat(null),
    tick: u64 = 0,
    scratch: []u8,
    /// Where to look for a free cluster next.
    hint: u32 = 2,
    /// Free clusters, if known.
    free: ?u32 = null,
    /// It was not cleanly unmounted before this.
    was_dirty: bool,
    /// This has marked it as in use.
    marked: bool = false,
    /// Leave FAT12 entries that lie in two sectors for last. Other drivers do not, and a test
    /// turns it off to get volumes like theirs.
    tidy: bool = true,
    broken: bool = false,

    pub fn open(gpa: Allocator, dev: device.Device, options: Options) Error!Volume {
        const geo = try Geometry.read(dev);
        const needed = (@as(u64, geo.entries()) * 3 + 1) / 2;
        const win_len: u32 = if (geo.kind == .fat12)
            @intCast(@min(geo.fat_len, std.mem.alignForward(u64, needed, geo.sector_size)))
        else
            4096;
        const win = try gpa.alloc(u8, win_len);
        errdefer gpa.free(win);
        const scratch = try gpa.alloc(u8, @max(geo.cluster_size, 4096));
        errdefer gpa.free(scratch);
        var v: Volume = .{
            .gpa = gpa,
            .dev = dev,
            .geo = geo,
            .now = options.now,
            .writable = options.write,
            .win = win,
            .scratch = scratch,
            .was_dirty = false,
        };
        if (geo.state_at) |at| {
            var b: [1]u8 = undefined;
            try dev.read(at, &b);
            v.was_dirty = b[0] & 1 != 0;
        }
        if (geo.cleanBit()) |bit| if (try v.link(1) & bit == 0) {
            v.was_dirty = true;
        };
        try v.readInfo();
        return v;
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
        v.gpa.free(v.win);
        v.gpa.free(v.scratch);
        v.* = undefined;
    }

    /// Everything done so far is on the disk after this, and the volume is marked clean if it
    /// was so before.
    pub fn sync(v: *Volume) Error!void {
        if (!v.marked) return;
        if (v.broken) return error.Broken;
        try v.barrier();
        try v.writeInfo(try v.freeClusters());
        if (!v.was_dirty) {
            try v.barrier();
            try v.setState(false);
        }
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
        try v.flushWindow();
        if (v.broken) return error.Broken;
        v.dev.flush() catch |e| {
            v.broken = true;
            return e;
        };
    }

    /// Change one sector.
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
        v.marked = true;
        errdefer v.marked = false;
        try v.setState(true);
        try v.writeInfo(null);
        try v.barrier();
    }

    /// The mark that Windows and Linux leave while a volume is mounted, in both of its places.
    fn setState(v: *Volume, dirty: bool) Error!void {
        if (v.geo.state_at) |at| {
            var b: [1]u8 = undefined;
            try v.dev.read(at, &b);
            b[0] = b[0] & 0xfe | @intFromBool(dirty);
            try v.patch(at, &b);
        }
        if (v.geo.cleanBit()) |bit| {
            const old = try v.link(1);
            try v.setLink(1, if (dirty) old & ~bit else old | bit);
        }
    }

    fn infoAt(v: *Volume) ?u64 {
        return if (v.geo.info_sector == 0) null else @as(u64, v.geo.info_sector) * v.geo.sector_size;
    }

    fn infoOk(b: *const [512]u8) bool {
        return rd(u32, b, 0) == 0x41615252 and rd(u32, b, 484) == 0x61417272 and rd(u32, b, 508) == 0xaa550000;
    }

    /// The count of free clusters is only believed if the volume was left in order.
    fn readInfo(v: *Volume) Error!void {
        const at = v.infoAt() orelse return;
        var b: [512]u8 = undefined;
        try v.dev.read(at, &b);
        if (!infoOk(&b)) return;
        const count = rd(u32, &b, 488);
        if (!v.was_dirty and count <= v.geo.clusters) v.free = count;
        const at_next = rd(u32, &b, 492);
        if (v.geo.valid(at_next)) v.hint = at_next;
    }

    pub fn writeInfo(v: *Volume, count: ?u32) Error!void {
        const at = v.infoAt() orelse return;
        var b: [512]u8 = undefined;
        try v.dev.read(at, &b);
        if (!infoOk(&b)) return;
        wr(u32, &b, 488, count orelse 0xffff_ffff);
        wr(u32, &b, 492, v.hint);
        try v.patch(at, &b);
    }

    // --- the FAT

    fn window(v: *Volume, off: u64) Error!usize {
        const base = off - off % v.win.len;
        if (v.win_len == 0 or base != v.win_at) {
            try v.flushWindow();
            v.win_len = 0;
            const n: usize = @intCast(@min(v.win.len, v.geo.fat_len - base));
            const copy: u64 = v.geo.active orelse 0;
            try v.dev.read(v.geo.fat_start + copy * v.geo.fat_len + base, v.win[0..n]);
            v.win_at = base;
            v.win_len = n;
        }
        return @intCast(off - base);
    }

    fn flushWindow(v: *Volume) Error!void {
        const ss = v.geo.sector_size;
        var i: usize = 0;
        while (v.win_dirty != 0) {
            i = @ctz(v.win_dirty);
            const n = @ctz(~(v.win_dirty >> @intCast(i)));
            const part = v.win[i * ss .. (i + n) * ss];
            for (0..v.geo.fats) |copy| {
                if (v.geo.active) |a| if (a != copy) continue;
                try v.put(v.geo.fat_start + copy * v.geo.fat_len + v.win_at + i * ss, part);
            }
            for (i..i + n) |k| v.win_dirty &= ~(@as(u32, 1) << @intCast(k));
        }
    }

    fn entryAt(v: *const Volume, n: u32) u64 {
        return switch (v.geo.kind) {
            .fat12 => @as(u64, n) + n / 2,
            .fat16 => @as(u64, n) * 2,
            .fat32 => @as(u64, n) * 4,
        };
    }

    pub fn link(v: *Volume, n: u32) Error!u32 {
        std.debug.assert(n < v.geo.entries());
        const i = try v.window(v.entryAt(n));
        return switch (v.geo.kind) {
            .fat12 => rd(u16, v.win, i) >> @as(u4, if (n & 1 != 0) 4 else 0) & 0xfff,
            .fat16 => rd(u16, v.win, i),
            .fat32 => rd(u32, v.win, i) & 0x0fff_ffff,
        };
    }

    pub fn setLink(v: *Volume, n: u32, value: u32) Error!void {
        std.debug.assert(n < v.geo.entries());
        const i = try v.window(v.entryAt(n));
        var last = i + 1;
        switch (v.geo.kind) {
            .fat12 => {
                const old = rd(u16, v.win, i);
                const x: u16 = @intCast(value & 0xfff);
                wr(u16, v.win, i, if (n & 1 != 0) old & 0xf | x << 4 else old & 0xf000 | x);
            },
            .fat16 => wr(u16, v.win, i, @intCast(value & 0xffff)),
            .fat32 => {
                // The upper four bits are not ours.
                wr(u32, v.win, i, (rd(u32, v.win, i) & 0xf000_0000) | (value & 0x0fff_ffff));
                last = i + 3;
            },
        }
        const ss = v.geo.sector_size;
        v.win_dirty |= @as(u32, 1) << @intCast(i / ss) | @as(u32, 1) << @intCast(last / ss);
    }

    /// The cluster after `n` in its chain, or null at the end.
    pub fn follow(v: *Volume, n: u32) Error!?u32 {
        const x = try v.link(n);
        if (x > v.geo.bad()) return null;
        return if (v.geo.valid(x)) x else error.Corrupt;
    }

    /// Whether the entry of `n` lies in two sectors, so that a power cut can leave half of it.
    pub fn straddles(v: *const Volume, n: u32) bool {
        return v.geo.kind == .fat12 and v.entryAt(n) % atom == atom - 1;
    }

    const Wanted = union(enum) {
        /// Prefers entries in one sector, to be able to change them later in one step.
        file,
        /// Never takes one in two sectors, which could not grow.
        dir,
        /// To go behind this directory cluster, whose entry lies in two sectors. The entry
        /// says "end" now. The new number is one that, half written, says the same or itself.
        behind: u32,
    };

    fn alloc(v: *Volume, wanted: Wanted) Error!u32 {
        if (v.free == 0) return error.NoSpaceLeft;
        const total = v.geo.clusters;
        var n = if (v.geo.valid(v.hint)) v.hint else 2;
        var second: ?u32 = null;
        for (0..total) |_| {
            if (try v.link(n) == 0) {
                const good = switch (wanted) {
                    .file, .dir => !v.tidy or !v.straddles(n),
                    .behind => |p| !v.straddles(n) and if (p & 1 != 0) n & 0xf == 0xf else n & 0xff == 0xff,
                };
                if (good) break;
                if (wanted == .file and second == null) second = n;
            }
            n = if (n + 1 == v.geo.entries()) 2 else n + 1;
        } else n = second orelse return error.NoSpaceLeft;
        try v.setLink(n, v.geo.eoc());
        if (v.free) |*c| c.* -|= 1;
        v.hint = if (n + 1 == v.geo.entries()) 2 else n + 1;
        return n;
    }

    /// Nothing on the disk may refer to the chain any more.
    fn freeChain(v: *Volume, start: u32) Error!void {
        // The caller must not take this for a failure of the change that came before.
        errdefer v.broken = true;
        var n = start;
        // A chain that runs into itself finds an entry that is zero already, unless the device
        // does not keep what it is given.
        for (0..v.geo.clusters) |_| {
            if (!v.geo.valid(n)) return;
            const x = try v.link(n);
            if (x == 0 or x == v.geo.bad()) return;
            try v.setLink(n, 0);
            if (v.free) |*c| c.* += 1;
            if (x > v.geo.bad()) return;
            n = x;
        }
        if (v.geo.valid(n)) return error.Corrupt;
    }

    pub fn freeClusters(v: *Volume) Error!u32 {
        if (v.free) |n| return n;
        var count: u32 = 0;
        for (2..v.geo.entries()) |n| count += @intFromBool(try v.link(@intCast(n)) == 0);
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

    fn forget(v: *Volume, start: u32) void {
        for (&v.images) |*slot| if (slot.*) |m| if (m.start == start) v.dropSlot(slot);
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
            if (m.start == dir.start) {
                m.used = v.tick;
                return m;
            }
            if (oldest.*) |o| if (m.used < o.used) {
                oldest = slot;
            };
        }
        const m = try v.gpa.create(Image);
        m.* = .{ .start = dir.start, .used = v.tick };
        errdefer {
            m.deinit(v.gpa);
            v.gpa.destroy(m);
        }
        if (dir.start == 0) {
            const slots = try m.slots.addManyAsSlice(v.gpa, v.geo.root_slots);
            try v.dev.read(v.geo.root_start, std.mem.sliceAsBytes(slots));
        } else {
            var n: ?u32 = dir.start;
            while (n) |c| : (n = try v.follow(c)) {
                if (!v.geo.valid(c) or (m.clusters.items.len + 1) * v.geo.cluster_size > @max(max_dir_bytes, v.geo.cluster_size)) return error.Corrupt;
                try m.clusters.append(v.gpa, c);
                const slots = try m.slots.addManyAsSlice(v.gpa, v.geo.cluster_size / f.slot_size);
                try v.dev.read(v.geo.clusterAt(c), std.mem.sliceAsBytes(slots));
            }
        }
        m.findEnd();
        v.dropSlot(oldest);
        oldest.* = m;
        return m;
    }

    fn slotAt(v: *const Volume, m: *const Image, i: u32) u64 {
        const off = @as(u64, i) * f.slot_size;
        if (m.start == 0) return v.geo.root_start + off;
        return v.geo.clusterAt(m.clusters.items[@intCast(off / v.geo.cluster_size)]) + off % v.geo.cluster_size;
    }

    /// Write the sectors that hold these slots, from memory.
    fn writeSlots(v: *Volume, m: *const Image, first: u32, count: u32) Error!void {
        const per = v.geo.sector_size / f.slot_size;
        var i = first - first % per;
        while (i < first + count) : (i += per)
            try v.put(v.slotAt(m, i), std.mem.sliceAsBytes(m.slots.items[i..][0..per]));
    }

    pub fn root(v: *const Volume) Dir {
        return .{ .start = v.geo.root_cluster };
    }

    fn nodeFrom(v: *const Volume, dir: Dir, raw: *const Slot, found: *const f.Found) Node {
        var n: Node = .{
            .dir = dir,
            .first = found.first,
            .slot = found.slot,
            .raw = raw.*,
            .start = f.startOf(&v.geo, raw),
            .size = rd(u32, raw, 28),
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
            const found = f.next(m.live(), it.slot, !it.dir.eql(it.v.root())) orelse return null;
            it.slot = found.slot + 1;
            return it.v.nodeFrom(it.dir, &m.slots.items[found.slot], &found);
        }
    };

    pub fn iterate(v: *Volume, dir: Dir) Iterator {
        return .{ .v = v, .dir = dir };
    }

    fn search(v: *Volume, dir: Dir, units: []const u16) Error!?Node {
        const m = try v.load(dir);
        var at: u32 = 0;
        while (f.next(m.live(), at, !dir.eql(v.root()))) |found| : (at = found.slot + 1) {
            const raw = &m.slots.items[found.slot];
            if (names.eql(found.units.slice(), units) or
                (found.first != found.slot and names.eql(f.showShort(raw).slice(), units)))
                return v.nodeFrom(dir, raw, &found);
        }
        return null;
    }

    /// A name in a directory, by its long or its short name.
    pub fn find(v: *Volume, dir: Dir, name: []const u8) Error!?Node {
        const u: names.Units = try .from(name);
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

    /// Clusters that a file of this size has.
    pub fn clustersFor(v: *const Volume, size: u64) u32 {
        return @intCast(ceilDiv(u64, size, v.geo.cluster_size));
    }

    /// The cluster with number `index` in the file. Remembers where it was.
    fn seek(v: *Volume, n: *Node, index: u32) Error!u32 {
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

    /// Fills `buf` from `off` on; less only at the end of the file.
    pub fn read(v: *Volume, n: *Node, off: u64, buf: []u8) Error!usize {
        if (n.isDir()) return error.IsDirectory;
        // More clusters than there are: the chain has to run in a circle.
        if (v.clustersFor(n.size) > v.geo.clusters) return error.Corrupt;
        if (off >= n.size) return 0;
        const len: usize = @intCast(@min(buf.len, n.size - off));
        var done: usize = 0;
        while (done < len) {
            const at = off + done;
            const in = at % v.geo.cluster_size;
            const c = try v.seek(n, @intCast(at / v.geo.cluster_size));
            const part: usize = @intCast(@min(len - done, v.geo.cluster_size - in));
            try v.dev.read(v.geo.clusterAt(c) + in, buf[done..][0..part]);
            done += part;
        }
        return len;
    }

    // --- changing directories

    /// The entry is still where it was and still means the same clusters.
    fn fresh(v: *Volume, n: *const Node) Error!*Image {
        const m = try v.load(n.dir);
        if (n.slot >= m.end or !std.mem.eql(u8, &m.slots.items[n.slot], &n.raw)) return error.Stale;
        return m;
    }

    fn stamp(v: *const Volume, s: *Slot, new: bool) void {
        const t: Time = .fromUnix(v.now);
        if (new) {
            s[13] = t.fine;
            wr(u16, s, 14, t.time);
            wr(u16, s, 16, t.date);
        }
        wr(u16, s, 18, t.date);
        wr(u16, s, 22, t.time);
        wr(u16, s, 24, t.date);
    }

    /// Replace the 32 bytes of an entry, in one sector.
    fn updateSlot(v: *Volume, n: *Node, raw: Slot) Error!void {
        const m = try v.fresh(n);
        m.slots.items[n.slot] = raw;
        try v.writeSlots(m, n.slot, 1);
        n.raw = raw;
        n.start = f.startOf(&v.geo, &raw);
        n.size = rd(u32, &raw, 28);
        if (n.at != 0 and n.start == 0) n.at = 0;
    }

    /// A long and a short name with everything else, as they will lie in the directory.
    const Set = struct {
        slots: [21]Slot,
        count: u32,

        fn slice(s: *const Set) []const Slot {
            return s.slots[0..s.count];
        }
    };

    /// `but` is a slot whose short name may be taken: that of the entry that goes away.
    fn makeSet(v: *Volume, dir: Dir, units: []const u16, like: *const Slot, but: ?u32) Error!Set {
        const s = f.makeShort(units);
        const m = try v.load(dir);
        var short = s.raw;
        var try_n: u32 = 0;
        if (s.lossy) {
            try_n = 1;
            short = f.numbered(&s.raw, units, 1);
        }
        while (taken(m, &short, but)) {
            // The directory has fewer entries than there are numbers to try.
            if (try_n > 4 * f.max_dir_slots) return error.DirectoryFull;
            try_n += 1;
            short = f.numbered(&s.raw, units, try_n);
        }
        var set: Set = .{ .slots = undefined, .count = 0 };
        if (!s.exact or try_n != 0) set.count = f.putLong(set.slots[0..20], units, &short);
        const last = &set.slots[set.count];
        last.* = like.*;
        last[0..11].* = short;
        last[12] = if (try_n == 0) s.case else 0;
        set.count += 1;
        return set;
    }

    fn taken(m: *const Image, short: *const [11]u8, but: ?u32) bool {
        for (m.live(), 0..) |*s, i| {
            if (s[0] == 0xe5 or f.isLong(s) or (but != null and i == but.?)) continue;
            if (std.mem.eql(u8, s[0..11], short)) return true;
        }
        return false;
    }

    fn grow(v: *Volume, m: *Image) Error!void {
        if (m.start == 0) return error.DirectoryFull;
        const per = v.geo.cluster_size / f.slot_size;
        if (m.slots.items.len + per > f.max_dir_slots) return error.DirectoryFull;
        try m.clusters.ensureUnusedCapacity(v.gpa, 1);
        try m.slots.ensureUnusedCapacity(v.gpa, per);
        const last = m.clusters.items[m.clusters.items.len - 1];
        const halves = v.straddles(last);
        if (halves and try v.link(last) != v.geo.eoc()) return error.NotAtomic;
        const c = try v.alloc(if (halves) .{ .behind = last } else .dir);
        try v.zeroCluster(c);
        try v.barrier();
        // No barrier: names in a cluster that the directory does not have yet do no harm.
        try v.setLink(last, c);
        m.clusters.appendAssumeCapacity(c); // zig-lens-ignore: ASSUME-CAPACITY reserved at the top
        @memset(m.slots.addManyAsSliceAssumeCapacity(per), @splat(0));
    }

    fn zeroCluster(v: *Volume, c: u32) Error!void {
        @memset(v.scratch, 0);
        try v.put(v.geo.clusterAt(c), v.scratch[0..v.geo.cluster_size]);
    }

    /// Put a set into free slots. It exists from the moment its last slot is written.
    fn addSet(v: *Volume, dir: Dir, set: *const Set) Error!u32 {
        const m = try v.load(dir);
        const n = set.count;
        const at = while (true) {
            var run: u32 = 0;
            const here = for (0..m.slots.items.len) |i| {
                run = if (m.isFree(@intCast(i))) run + 1 else 0;
                if (run == n) break i + 1 - n;
            } else null;
            if (here) |h| break @as(u32, @intCast(h));
            try v.grow(m);
        };
        try v.clearPast(m, at + n);
        const short = at + n - 1;
        const edge = short - short % atom_slots;
        // A sector of the filesystem can be more than what is written whole, so that the rest
        // may not even be in memory yet.
        if (at < edge) {
            for (set.slots[0 .. edge - at], m.slots.items[at..edge]) |s, *d| d.* = s;
            try v.writeSlots(m, at, edge - at);
            try v.barrier();
        }
        for (@max(at, edge)..short + 1) |i| m.slots.items[i] = set.slots[i - at];
        try v.writeSlots(m, @max(at, edge), short + 1 - @max(at, edge));
        try v.barrier();
        m.end = @max(m.end, at + n);
        return short;
    }

    /// Slots after the end may hold anything. Before the end moves to `end`, take care that it
    /// is one, whichever of the new sectors arrive.
    fn clearPast(v: *Volume, m: *Image, end: u32) Error!void {
        if (end <= m.end) return;
        const upto = @min(end + 1, m.slots.items.len);
        var any = false;
        for (m.slots.items[m.end..upto]) |*s| if (s[0] != 0) {
            s.* = @splat(0);
            any = true;
        };
        if (!any) return;
        try v.writeSlots(m, m.end, @intCast(upto - m.end));
        try v.barrier();
    }

    /// Take an entry out of its directory. Its clusters are not touched.
    fn dropSet(v: *Volume, n: *const Node) Error!void {
        const m = try v.fresh(n);
        const edge = @max(n.first, n.slot - n.slot % atom_slots);
        for (m.slots.items[edge .. n.slot + 1]) |*s| s[0] = 0xe5;
        try v.writeSlots(m, edge, n.slot + 1 - edge);
        try v.barrier();
        if (edge == n.first) return;
        for (m.slots.items[n.first..edge]) |*s| s[0] = 0xe5;
        try v.writeSlots(m, n.first, edge - n.first);
    }

    // --- for fat_check

    /// The slots in use of a directory. Good until the next call.
    pub fn slotsOf(v: *Volume, dir: Dir) Error![]const Slot {
        return (try v.load(dir)).live();
    }

    /// Mark one slot as unused.
    pub fn eraseSlot(v: *Volume, dir: Dir, slot: u32) Error!void {
        const m = try v.load(dir);
        m.slots.items[slot][0] = 0xe5;
        try v.writeSlots(m, slot, 1);
    }

    /// An empty file has no clusters.
    pub fn dropStart(v: *Volume, n: *Node) Error!void {
        var raw = n.raw;
        f.setStart(&raw, 0);
        try v.updateSlot(n, raw);
    }

    // --- changing files

    /// A chain that nothing refers to yet, filled from `source`.
    const Chain = struct { start: u32 = 0, size: u32 = 0 };

    fn store(v: *Volume, source: *std.Io.Reader) Error!Chain {
        var c: Chain = .{};
        errdefer if (!v.broken) v.freeChain(c.start) catch {};
        var last: u32 = 0;
        const cs = v.geo.cluster_size;
        while (true) {
            const buf = v.scratch[0..cs];
            const n = source.readSliceShort(buf) catch return error.ReadFailed;
            if (n == 0) break;
            if (n > max_file_size - c.size) return error.FileTooBig;
            const at = try v.alloc(.file);
            if (last == 0) c.start = at else try v.setLink(last, at);
            last = at;
            // Not what was in memory or on the disk before.
            @memset(buf[n..], 0);
            try v.put(v.geo.clusterAt(at), buf);
            c.size += @intCast(n);
            if (n < cs) break;
        }
        return c;
    }

    /// Lets a chain be the source of another.
    const ChainReader = struct {
        v: *Volume,
        node: *Node,
        off: u64 = 0,
        /// Up to here the file, from there on zeros up to `end`.
        have: u64,
        end: u64,
        failed: ?Error = null,
        interface: std.Io.Reader,

        fn init(v: *Volume, node: *Node, have: u64, end: u64) ChainReader {
            return .{ .v = v, .node = node, .have = have, .end = end, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 } };
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const c: *ChainReader = @alignCast(@fieldParentPtr("interface", r));
            if (c.off == c.end) return error.EndOfStream;
            var buf: [4096]u8 = undefined;
            const n = limit.minInt(@intCast(@min(buf.len, c.end - c.off)));
            @memset(buf[0..n], 0);
            if (c.off < c.have) {
                const part: usize = @intCast(@min(n, c.have - c.off));
                _ = c.v.read(c.node, c.off, buf[0..part]) catch |e| {
                    c.failed = e;
                    return error.ReadFailed;
                };
            }
            try w.writeAll(buf[0..n]);
            c.off += n;
            return n;
        }
    };

    /// A copy of the first `have` bytes, with zeros up to `size`.
    fn copyChain(v: *Volume, n: *Node, have: u64, size: u64) Error!Chain {
        var r: ChainReader = .init(v, n, have, size);
        return v.store(&r.interface) catch |e| return r.failed orelse e;
    }

    fn setChain(v: *Volume, n: *Node, c: Chain) Error!void {
        const old = n.start;
        var raw = n.raw;
        f.setStart(&raw, c.start);
        wr(u32, &raw, 28, c.size);
        raw[11] |= Attr.archive;
        v.stamp(&raw, false);
        try v.updateSlot(n, raw);
        n.at = 0;
        try v.barrier();
        try v.freeChain(old);
    }

    fn mayChange(n: *const Node) Error!void {
        if (n.isDir()) return error.IsDirectory;
        if (n.raw[11] & Attr.read_only != 0) return error.AccessDenied;
    }

    /// Make a file, or give one that exists new contents. A power cut leaves the old contents
    /// or the new ones, so there has to be room for both.
    pub fn writeFile(v: *Volume, dir: Dir, name: []const u8, source: *std.Io.Reader) Error!Node {
        try v.begin();
        const units: names.Units = try .new(name);
        const existing = try v.search(dir, units.slice());
        if (existing) |n| try mayChange(&n);
        const c = try v.store(source);
        errdefer if (!v.broken) v.freeChain(c.start) catch {};
        try v.barrier();
        if (existing) |n| {
            var node = n;
            try v.setChain(&node, c);
            return node;
        }
        var raw: Slot = @splat(0);
        raw[11] = Attr.archive;
        f.setStart(&raw, c.start);
        wr(u32, &raw, 28, c.size);
        v.stamp(&raw, true);
        return v.create(dir, units.slice(), &raw);
    }

    fn create(v: *Volume, dir: Dir, units: []const u16, raw: *const Slot) Error!Node {
        const set = try v.makeSet(dir, units, raw, null);
        const slot = try v.addSet(dir, &set);
        return v.nodeAt(dir, slot + 1 - set.count);
    }

    fn nodeAt(v: *Volume, dir: Dir, first: u32) Error!Node {
        const m = try v.load(dir);
        const found = f.next(m.live(), first, !dir.eql(v.root())) orelse return error.Corrupt;
        return v.nodeFrom(dir, &m.slots.items[found.slot], &found);
    }

    pub fn makeDir(v: *Volume, dir: Dir, name: []const u8) Error!Node {
        try v.begin();
        const units: names.Units = try .new(name);
        if (try v.search(dir, units.slice()) != null) return error.AlreadyExists;
        const c = try v.alloc(.dir);
        errdefer if (!v.broken) v.freeChain(c) catch {};
        var raw: Slot = @splat(0);
        raw[11] = Attr.directory;
        f.setStart(&raw, c);
        v.stamp(&raw, true);
        @memset(v.scratch, 0);
        for ([2][]const u8{ ".", ".." }, [2]u32{ c, v.parentNumber(dir) }, 0..) |dots, start, i| {
            const s = v.scratch[i * f.slot_size ..][0..f.slot_size];
            s.* = raw;
            @memset(s[0..11], ' ');
            @memcpy(s[0..dots.len], dots);
            f.setStart(s, start);
        }
        try v.put(v.geo.clusterAt(c), v.scratch[0..v.geo.cluster_size]);
        try v.barrier();
        return v.create(dir, units.slice(), &raw);
    }

    /// What ".." says in a directory in `dir`.
    pub fn parentNumber(v: *const Volume, dir: Dir) u32 {
        return if (dir.eql(v.root())) 0 else dir.start;
    }

    /// Remove a file, or a directory with nothing in it.
    pub fn remove(v: *Volume, n: *const Node) Error!void {
        try v.begin();
        if (n.isDir()) {
            const sub = try n.asDir();
            // A damaged tree can hold a directory that has itself inside.
            if (sub.eql(v.root()) or sub.eql(n.dir)) return error.Corrupt;
            const m = try v.load(sub);
            if (f.next(m.live(), 0, true) != null) return error.DirectoryNotEmpty;
            if (f.unnamed(m.live(), 0, true) != null) return error.Corrupt;
        } else try mayChange(n);
        try v.dropSet(n);
        if (n.isDir()) v.forget(n.start);
        try v.freeChain(n.start);
    }

    /// Set or clear the attributes in `Attr.settable`, and the time of the last change.
    pub fn setMeta(v: *Volume, n: *Node, attributes: ?u8, modified: ?i64) Error!void {
        try v.begin();
        var raw = n.raw;
        if (attributes) |a| raw[11] = (raw[11] & ~@as(u8, Attr.settable)) | (a & Attr.settable);
        if (modified) |s| {
            const t: Time = .fromUnix(s);
            wr(u16, &raw, 22, t.time);
            wr(u16, &raw, 24, t.date);
        }
        try v.updateSlot(n, raw);
    }

    /// Write into a file, past its end too; a gap is filled with zeros. What was there is
    /// overwritten in place, so a power cut can leave a mixture of old and new contents.
    pub fn write(v: *Volume, n: *Node, off: u64, bytes: []const u8) Error!void {
        try v.begin();
        try mayChange(n);
        _ = try v.fresh(n);
        if (v.clustersFor(n.size) > v.geo.clusters) return error.Corrupt;
        if (bytes.len == 0) return;
        if (off > max_file_size or bytes.len > max_file_size - off) return error.FileTooBig;
        const end = off + bytes.len;
        if (end > n.size) try v.extend(n, off, end);
        var done: usize = 0;
        while (done < bytes.len) {
            const at = off + done;
            const c = try v.seek(n, @intCast(at / v.geo.cluster_size));
            done += try v.overwrite(c, @intCast(at % v.geo.cluster_size), bytes[done..]);
        }
        try v.barrier();
        var raw = n.raw;
        wr(u32, &raw, 28, @intCast(@max(n.size, end)));
        raw[11] |= Attr.archive;
        v.stamp(&raw, false);
        try v.updateSlot(n, raw);
        try v.barrier();
    }

    /// As much of `bytes` as goes into the rest of a cluster.
    fn overwrite(v: *Volume, c: u32, in: u32, bytes: []const u8) Error!usize {
        const ss = v.geo.sector_size;
        const len: u32 = @intCast(@min(bytes.len, v.geo.cluster_size - in));
        const first = in - in % ss;
        const buf = v.scratch[0 .. std.mem.alignForward(u32, in + len, ss) - first];
        const base = v.geo.clusterAt(c) + first;
        if (len != buf.len) try v.dev.read(base, buf);
        @memcpy(buf[in - first ..][0..len], bytes[0..len]);
        try v.put(base, buf);
        return len;
    }

    /// Give the file clusters for `end` bytes, with zeros from its size to `off`. The size in
    /// the directory stays, except that a file without any clusters gets them all at once.
    fn extend(v: *Volume, n: *Node, off: u64, end: u64) Error!void {
        const have = v.clustersFor(n.size);
        const want = v.clustersFor(end);
        if (have != 0) {
            const last = try v.seek(n, have - 1);
            if (want > have and v.straddles(last)) {
                // Its entry cannot be changed in one step: a copy takes its place.
                const c = try v.copyChain(n, n.size, end);
                errdefer if (!v.broken) v.freeChain(c.start) catch {};
                try v.barrier();
                try v.setChain(n, c);
                return;
            }
            // Zeros up to `off` in the last cluster that there is.
            const in: u32 = n.size - (have - 1) * v.geo.cluster_size;
            const stop: u32 = @intCast(@min(v.geo.cluster_size, @max(off, n.size) - @as(u64, have - 1) * v.geo.cluster_size));
            var at = in;
            const none: [512]u8 = @splat(0);
            while (at < stop) at += @intCast(try v.overwrite(last, at, none[0..@min(none.len, stop - at)]));
            if (want == have) return;
        }
        var first: u32 = 0;
        errdefer if (!v.broken) v.freeChain(first) catch {};
        var prev: u32 = 0;
        for (have..want) |_| {
            const c = try v.alloc(.file);
            if (prev == 0) first = c else try v.setLink(prev, c);
            prev = c;
            try v.zeroCluster(c);
        }
        try v.barrier();
        if (have == 0) {
            // Zeros for now. An entry with a chain and no size would be damage.
            var raw = n.raw;
            f.setStart(&raw, first);
            wr(u32, &raw, 28, @intCast(end));
            try v.updateSlot(n, raw);
            first = 0;
            n.at = 0;
        } else {
            const last = try v.seek(n, have - 1);
            // Whatever hangs on the old end was not part of the file.
            const rest = try v.follow(last);
            try v.setLink(last, first);
            first = 0;
            try v.barrier();
            if (rest) |r| try v.freeChain(r);
        }
        try v.barrier();
    }

    /// Make a file shorter, or longer with zeros.
    pub fn resize(v: *Volume, n: *Node, size: u64) Error!void {
        try v.begin();
        try mayChange(n);
        _ = try v.fresh(n);
        if (size > max_file_size) return error.FileTooBig;
        if (v.clustersFor(n.size) > v.geo.clusters) return error.Corrupt;
        if (size == n.size) return;
        const old = n.start;
        const keep = v.clustersFor(size);
        if (size > n.size) {
            try v.extend(n, size, size);
        } else if (keep != 0) {
            const last = try v.seek(n, keep - 1);
            if (v.straddles(last) and try v.follow(last) != null) {
                const c = try v.copyChain(n, size, size);
                errdefer if (!v.broken) v.freeChain(c.start) catch {};
                try v.barrier();
                return v.setChain(n, c);
            }
        }
        var raw = n.raw;
        wr(u32, &raw, 28, @intCast(size));
        if (size == 0) f.setStart(&raw, 0);
        v.stamp(&raw, false);
        const longer = size > n.size;
        try v.updateSlot(n, raw);
        try v.barrier();
        if (longer) return;
        if (size == 0) return v.freeChain(old);
        const last = try v.seek(n, keep - 1);
        const rest = try v.follow(last) orelse return;
        try v.setLink(last, v.geo.eoc());
        try v.barrier();
        try v.freeChain(rest);
    }

    pub const RenameOptions = struct {
        /// Take the place of a file that has the new name already.
        replace: bool = false,
        /// Where a directory cannot be moved in one step, do it in several. A power cut in
        /// between leaves it in two places, which fsck may resolve by emptying it.
        unordered: bool = false,
    };

    /// Give a file or directory another name, another parent, or both.
    ///
    /// FAT has no way to change two sectors at once. If the new entry fits next to the old one,
    /// one write does it. A file is copied otherwise, and the copy is complete before the old
    /// one goes. A directory cannot be copied: that is `error.NotAtomic`, as is a short name that
    /// becomes a long one of the same letters.
    pub fn rename(v: *Volume, old: *const Node, dir: Dir, name: []const u8, options: RenameOptions) Error!Node {
        try v.begin();
        _ = try v.fresh(old);
        const units: names.Units = try .new(name);
        var target = try v.search(dir, units.slice());
        var itself = false;
        if (target) |*t| {
            if (t.dir.eql(old.dir) and t.slot == old.slot) {
                if (std.mem.eql(u8, t.name(), name)) return old.*;
                itself = true;
                target = null;
            } else {
                if (!options.replace) return error.AlreadyExists;
                if (old.isDir()) return error.AlreadyExists;
                try mayChange(t);
            }
        }
        if (old.isDir()) try v.notInside(try old.asDir(), dir);
        if (dir.eql(old.dir)) if (try v.renameInPlace(old, units.slice(), target)) |n| return n;
        if (itself) {
            if (old.first != old.slot) return v.respell(old, units.slice());
            // A second entry would have the same name until the first is gone.
            if (!options.unordered) return error.NotAtomic;
        }

        if (old.isDir()) {
            if (!options.unordered) return error.NotAtomic;
            const n = try v.create(dir, units.slice(), &old.raw);
            if (!dir.eql(old.dir)) {
                const m = try v.load(try old.asDir());
                if (m.end > 1 and std.mem.eql(u8, m.slots.items[1][0..11], "..         ")) {
                    f.setStart(&m.slots.items[1], v.parentNumber(dir));
                    try v.writeSlots(m, 1, 1);
                    try v.barrier();
                }
            }
            try v.dropSet(old);
            return n;
        }

        var from = old.*;
        const c: Chain = if (old.size == 0) .{} else try v.copyChain(&from, old.size, old.size);
        errdefer if (!v.broken) v.freeChain(c.start) catch {};
        try v.barrier();
        var raw = old.raw;
        f.setStart(&raw, c.start);
        const n = if (target) |t| n: {
            var node = t;
            // The name is the target's; all else comes from the old entry.
            raw[0..11].* = t.raw[0..11].*;
            raw[12] = t.raw[12];
            try v.updateSlot(&node, raw);
            try v.barrier();
            try v.freeChain(t.start);
            break :n node;
        } else try v.create(dir, units.slice(), &raw);
        try v.dropSet(old);
        try v.freeChain(old.start);
        return n;
    }

    /// Write the same long name in other letters. It is as long as the old one, and every
    /// mixture of the two is a name of the same file.
    fn respell(v: *Volume, old: *const Node, units: []const u16) Error!Node {
        const m = try v.fresh(old);
        var long: [20]Slot = undefined;
        const n = f.putLong(&long, units, old.raw[0..11]);
        std.debug.assert(n == old.slot - old.first);
        @memcpy(m.slots.items[old.first..][0..n], long[0..n]);
        try v.writeSlots(m, old.first, n);
        try v.barrier();
        return v.nodeAt(old.dir, old.first);
    }

    /// `dir` is not `sub`, nor anywhere below it.
    fn notInside(v: *Volume, sub: Dir, dir: Dir) Error!void {
        var d = dir;
        for (0..max_depth) |_| {
            if (d.eql(sub)) return error.BadName;
            if (d.eql(v.root())) return;
            const m = try v.load(d);
            if (m.end < 2 or !std.mem.eql(u8, m.slots.items[1][0..11], "..         ")) return error.Corrupt;
            const up = f.startOf(&v.geo, &m.slots.items[1]);
            d = if (up == 0) v.root() else .{ .start = up };
        }
        return error.Corrupt;
    }

    /// Put the new entry into the sector of the old one, so that one write removes the one and
    /// makes the other. Parts of the long name may lie in the sectors before. Null if there is
    /// no room.
    fn renameInPlace(v: *Volume, old: *const Node, units: []const u16, target: ?Node) Error!?Node {
        const base = old.slot - old.slot % atom_slots;
        if (target) |t| if (t.slot < base or t.slot >= base + atom_slots) return null;
        const set = try v.makeSet(old.dir, units, &old.raw, old.slot);
        const m = try v.load(old.dir);
        const n = set.count;
        const last_slot = @min(base + atom_slots, m.slots.items.len);
        if (n > last_slot) return null;
        const short: u32 = for (@max(base, n - 1)..last_slot) |p| {
            const start = p + 1 - n;
            if (p >= m.end and (start > m.end or (p + 1 < m.slots.items.len and m.slots.items[p + 1][0] != 0))) continue;
            for (start..p + 1) |i| {
                if (m.isFree(@intCast(i))) continue;
                if (i < base) break;
                if (i >= old.first and i <= old.slot) continue;
                if (target) |t| if (i >= t.first and i <= t.slot) continue;
                break;
            } else break @intCast(p);
        } else return null;
        const first = short + 1 - n;
        for (first..@max(first, @min(base, short + 1))) |i| m.slots.items[i] = set.slots[i - first];
        if (first < base) {
            try v.writeSlots(m, first, base - first);
            try v.barrier();
        }
        for (@max(old.first, base)..old.slot + 1) |i| m.slots.items[i][0] = 0xe5;
        if (target) |t| for (@max(t.first, base)..t.slot + 1) |i| {
            m.slots.items[i][0] = 0xe5;
        };
        for (@max(first, base)..short + 1) |i| m.slots.items[i] = set.slots[i - first];
        m.end = @max(m.end, short + 1);
        try v.writeSlots(m, base, @intCast(last_slot - base));
        try v.barrier();
        // Parts of the old names in sectors before this one.
        for ([2]?u32{ old.first, if (target) |t| t.first else null }) |maybe| if (maybe) |from| if (from < base) {
            for (from..base) |i| if (i < first) {
                m.slots.items[i][0] = 0xe5;
            };
            try v.writeSlots(m, from, base - from);
        };
        if (target) |t| try v.freeChain(t.start);
        return try v.nodeAt(old.dir, first);
    }
};
