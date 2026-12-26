//! ISO 9660: reading, with the names and attributes of Rock Ridge or the names of Joliet, and the
//! boot catalog of El Torito. `Builder` makes images.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("iso_format.zig");
const unix = @import("squashfs_format.zig");
const show = @import("show.zig").show;
const rd = @import("bytes.zig").rd;
const Allocator = std.mem.Allocator;

pub const Kind = unix.Kind;
pub const Boot = f.Boot;
pub const check = @import("iso_check.zig").check;
pub const Builder = @import("iso_write.zig").Builder;
pub const write = @import("iso_write.zig");
pub const empty_dirs = false;
pub const max_depth = 1024;

pub const Error = device.Error || Allocator.Error || error{
    /// Not ISO 9660, or one that is cut short.
    NotIso,
    Corrupt,
    /// Interleaved, sparse or compressed files.
    UnsupportedLayout,
    /// The image has no names of the kind that was asked for.
    NoSuchTree,
    NotFound,
    BadName,
    NameTooLong,
    IsDirectory,
    NotDirectory,
    WrongKind,
};

pub const Tree = enum { rock_ridge, joliet, plain };

pub const Options = struct {
    /// Null for what Linux takes: Rock Ridge, then Joliet, then the names of ISO 9660 itself.
    tree: ?Tree = null,
};

pub const Dir = struct {
    /// In blocks.
    start: u64,
    len: u32,

    pub fn id(d: *const Dir) u64 {
        return d.start;
    }
};

pub const Time = struct {
    seconds: ?i64,

    pub fn toUnix(t: Time) ?i64 {
        return t.seconds;
    }
};

pub const Node = struct {
    kind: Kind,
    /// Permissions, without the type.
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    links: u32 = 1,
    mtime: ?i64,
    /// Of a file or the target of a symbolic link; 0 for the others.
    size: u64 = 0,
    /// Of a device, as `squashfs.Node.rdev` has it.
    rdev: u32 = 0,
    dir: Dir = undefined,
    unsupported: bool = false,
    /// Where its first record is on the disk, and the end of the directory that has it.
    record: u64,
    end: u64,
    name_buf: [names.max_bytes]u8 = undefined,
    name_len: u16 = 0,
    // Where the last read was: the part of the file that begins at `off` has its record at `at`.
    at: u64,
    off: u64 = 0,

    pub fn name(n: *const Node) []const u8 {
        return n.name_buf[0..n.name_len];
    }
    pub fn isDir(n: *const Node) bool {
        return n.kind == .directory;
    }
    pub fn asDir(n: *const Node) Error!Dir {
        return if (n.isDir()) n.dir else error.NotDirectory;
    }
    pub fn modified(n: *const Node) Time {
        return .{ .seconds = n.mtime };
    }
};

const Sector = struct { at: u64 = none, data: [f.sector]u8 = undefined };
const none = std.math.maxInt(u64);

/// What the system use areas of a record say.
const Attributes = struct {
    /// Type and permissions.
    mode: ?u32 = null,
    links: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    rdev: ?[2]u32 = null,
    mtime: ?i64 = null,
    name: [255]u8 = undefined,
    name_len: usize = 0,
    /// Where the directory is that has its place here.
    child: ?u32 = null,
    /// The directory is shown in another place.
    relocated: bool = false,
    /// It says that this is Rock Ridge.
    extension: bool = false,
    unsupported: bool = false,
    target: [max_target]u8 = undefined,
    target_len: usize = 0,
    /// The next part of the target begins a step, unless it is the first.
    step: bool = false,

    const max_target = 4096;

    fn text(a: *Attributes, bytes: []const u8) Error!void {
        if (bytes.len > max_target - a.target_len) return error.Corrupt;
        @memcpy(a.target[a.target_len..][0..bytes.len], bytes);
        a.target_len += bytes.len;
    }

    fn symlink(a: *Attributes, list: []const u8) Error!void {
        var rest = list;
        while (rest.len != 0) {
            if (rest.len < 2 or rest[1] > rest.len - 2) return error.Corrupt;
            const flags = rest[0];
            const bytes = rest[2..][0..rest[1]];
            rest = rest[2 + bytes.len ..];
            if (a.step) try a.text("/");
            a.step = flags & 1 == 0;
            switch (flags & ~@as(u8, 1)) {
                0 => try a.text(bytes),
                2 => try a.text("."),
                4 => try a.text(".."),
                8 => {
                    try a.text("/");
                    a.step = false;
                },
                else => return error.Corrupt,
            }
        }
    }
};

pub const Volume = struct {
    gpa: Allocator,
    dev: device.Device,
    /// The primary descriptor, that of Joliet, and the one whose tree is read.
    primary: f.Descriptor,
    joliet: ?f.Descriptor,
    tree: Tree,
    /// Bytes that Rock Ridge does not use in every system use area.
    skip: u8 = 0,
    top: Dir,
    /// Of El Torito; 0 is none.
    catalog: u32,
    block: u32,
    /// For records, and for what they continue with elsewhere.
    records: *Sector,
    areas: *Sector,

    pub fn open(gpa: Allocator, dev: device.Device, options: Options) Error!Volume {
        const records = try gpa.create(Sector);
        errdefer gpa.destroy(records);
        const areas = try gpa.create(Sector);
        errdefer gpa.destroy(areas);
        records.at = none;
        areas.at = none;
        var primary: ?f.Descriptor = null;
        var joliet: ?f.Descriptor = null;
        var catalog: u32 = 0;
        const b = &records.data;
        for (f.first_descriptor..f.first_descriptor + f.max_descriptors) |i| {
            if ((i + 1) * f.sector > dev.size) break;
            try dev.read(i * f.sector, b);
            if (!std.mem.eql(u8, b[1..6], "CD001")) break;
            switch (b[0]) {
                0 => if (catalog == 0 and std.mem.startsWith(u8, b[7..39], "EL TORITO SPECIFICATION")) {
                    catalog = rd(u32, b, 71);
                },
                1 => if (primary == null) {
                    primary = .parse(b);
                },
                2 => {
                    const d: f.Descriptor = .parse(b);
                    if (d.joliet and joliet == null) joliet = d;
                },
                255 => break,
                else => {},
            }
        }
        const p = primary orelse return error.NotIso;
        const bs = p.block_size;
        if (bs != 512 and bs != 1024 and bs != 2048) return error.NotIso;
        if (joliet) |j| if (j.block_size != bs) {
            joliet = null;
        };
        var v: Volume = .{
            .gpa = gpa,
            .dev = dev,
            .primary = p,
            .joliet = joliet,
            .tree = .plain,
            .top = undefined,
            .catalog = catalog,
            .block = bs,
            .records = records,
            .areas = areas,
        };
        v.top = try v.rootOf(&p);
        const rock = try v.rockRidge();
        v.tree = options.tree orelse if (rock != .none and (rock == .certain or joliet == null)) .rock_ridge else if (joliet != null) .joliet else .plain;
        switch (v.tree) {
            .rock_ridge => if (rock == .none) return error.NoSuchTree,
            .joliet => v.top = try v.rootOf(&(joliet orelse return error.NoSuchTree)),
            .plain => {},
        }
        return v;
    }

    pub fn close(v: *Volume) Error!void {
        v.deinit();
    }

    pub fn deinit(v: *Volume) void {
        v.gpa.destroy(v.records);
        v.gpa.destroy(v.areas);
        v.* = undefined;
    }

    pub fn rootOf(v: *Volume, d: *const f.Descriptor) Error!Dir {
        const r = f.Record.parse(&d.root) orelse return error.Corrupt;
        if (!r.isDir()) return error.Corrupt;
        return v.dirAt(r.start(), r.size);
    }

    fn dirAt(v: *Volume, start: u64, len: u32) Error!Dir {
        const at = start * v.block;
        if (start == 0 or len == 0 or at > v.dev.size or len > v.dev.size - at) return error.Corrupt;
        return .{ .start = start, .len = len };
    }

    /// Whether the first record of the root says so.
    fn rockRidge(v: *Volume) Error!enum { none, likely, certain } {
        var at = v.top.start * v.block;
        const r = try v.record(&at, at + v.top.len) orelse return error.Corrupt;
        // Behind the 14 bytes of CD-ROM XA, if it has them.
        for ([_]u8{ 0, 14 }) |off| {
            if (r.system.len < @as(usize, off) + 7) continue;
            const s = r.system[off..];
            if (!std.mem.eql(u8, s[0..2], "SP") or s[2] != 7 or s[4] != 0xbe or s[5] != 0xef) continue;
            var a: Attributes = .{};
            v.skip = 0;
            try v.attributes(s, &a);
            v.skip = s[6];
            return if (a.extension) .certain else .likely;
        }
        return .none;
    }

    pub fn info(v: *Volume, out: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
        const p = &v.primary;
        try out.print("type: iso9660\nsize: {d}\nblock: {d}\nnames: {s}\n", .{ @as(u64, p.blocks) * v.block, v.block, switch (v.tree) {
            .rock_ridge => "rock ridge",
            .joliet => "joliet",
            .plain => "iso9660",
        } });
        try out.writeAll("label: ");
        try show(out, std.mem.trimEnd(u8, &p.label, " \x00"));
        try out.print("\nmade: {d}\n", .{f.longDate(&p.created) orelse 0});
        var it = v.boots();
        while (try it.next()) |b| {
            try out.writeAll("boot: ");
            switch (b.platform) {
                0 => try out.writeAll("x86"),
                1 => try out.writeAll("ppc"),
                2 => try out.writeAll("mac"),
                0xef => try out.writeAll("efi"),
                else => |x| try out.print("platform {d}", .{x}),
            }
            try out.print(", {s}, {d} sectors at {d}{s}\n", .{ switch (b.media) {
                0 => "no emulation",
                1 => "1.2M floppy",
                2 => "1.44M floppy",
                3 => "2.88M floppy",
                4 => "hard disk",
                else => "unknown media",
            }, b.sectors, b.at, if (b.bootable) "" else ", not bootable" });
        }
    }

    // --- booting

    pub const Boots = struct {
        v: *Volume,
        at: u64,
        end: u64,
        platform: u8 = 0,
        /// Entries that the last header has yet.
        left: u32 = 0,
        last: bool = false,
        state: enum { validation, initial, rest } = .validation,

        fn entry(it: *Boots, e: *[32]u8) Error!void {
            if (it.at >= it.end) return error.Corrupt;
            try it.v.dev.read(it.at, e);
            it.at += 32;
        }

        pub fn next(it: *Boots) Error!?Boot {
            var e: [32]u8 = undefined;
            if (it.state == .validation) {
                if (it.v.catalog == 0) return null;
                try it.entry(&e);
                if (!f.validBoot(&e)) return error.Corrupt;
                it.platform = e[1];
                it.state = .initial;
            }
            if (it.state == .initial) {
                try it.entry(&e);
                it.state = .rest;
                return .parse(it.platform, &e);
            }
            while (it.left == 0) {
                if (it.last or it.at >= it.end) return null;
                try it.entry(&e);
                // Without any more sections there is nothing here.
                if (e[0] != 0x90 and e[0] != 0x91) return null;
                it.last = e[0] == 0x91;
                it.platform = e[1];
                it.left = rd(u16, &e, 2);
            }
            it.left -= 1;
            try it.entry(&e);
            const b: Boot = .parse(it.platform, &e);
            // More about how to choose this one.
            var more = e[1] & 0x20 != 0;
            while (more) {
                try it.entry(&e);
                if (e[0] != 0x44) return error.Corrupt;
                more = e[1] & 0x20 != 0;
            }
            return b;
        }
    };

    /// What the machine can start from; the first is what it takes by itself.
    pub fn boots(v: *Volume) Boots {
        const at = @as(u64, v.catalog) * f.sector;
        // Nobody has more than a few. The length is written nowhere.
        return .{ .v = v, .at = at, .end = @min(v.dev.size -| 31, at + 16 * f.sector) };
    }

    // --- records

    fn load(v: *Volume, s: *Sector, at: u64) Error!void {
        if (s.at == at) return;
        s.at = none;
        const len: usize = @intCast(@min(f.sector, v.dev.size -| at));
        @memset(s.data[len..], 0);
        try v.dev.read(at, s.data[0..len]);
        s.at = at;
    }

    /// The record at `at`, or the next one; `at` is where it was found. Good until the next call.
    /// Null at `end`.
    pub fn record(v: *Volume, at: *u64, end: u64) Error!?f.Record {
        while (at.* < end) {
            const in: usize = @intCast(at.* % f.sector);
            try v.load(v.records, at.* - in);
            const b = v.records.data[in..@intCast(@min(f.sector, end - (at.* - in)))];
            if (b[0] != 0) return f.Record.parse(b) orelse error.Corrupt;
            // No record goes from one sector to the next: this one has no more.
            at.* += f.sector - in;
        }
        return null;
    }

    /// Everything Rock Ridge says, beginning with the area in the record.
    fn attributes(v: *Volume, first: []const u8, a: *Attributes) Error!void {
        var area = first[@min(v.skip, first.len)..];
        // As many as Linux follows.
        for (0..32) |_| {
            var next: ?[3]u32 = null;
            while (area.len >= 4) {
                const len = area[2];
                // Filled up with zeros, or not for us.
                if (len < 4) break;
                if (len > area.len) return error.Corrupt;
                const e = area[0..len];
                area = area[len..];
                const is = struct {
                    fn is(x: []const u8, sig: *const [2]u8, least: usize) Error!bool {
                        if (!std.mem.eql(u8, x[0..2], sig)) return false;
                        return if (x.len < least) error.Corrupt else true;
                    }
                }.is;
                if (try is(e, "ST", 4)) break;
                if (try is(e, "CE", 28)) {
                    next = .{ rd(u32, e, 4), rd(u32, e, 12), rd(u32, e, 20) };
                } else if (try is(e, "ER", 8)) {
                    const id = e[8..][0..@min(e[4], e.len - 8)];
                    for ([_][]const u8{ "RRIP_1991A", "IEEE_P1282", "IEEE_1282" }) |x| {
                        if (std.mem.eql(u8, id, x)) a.extension = true;
                    }
                } else if (try is(e, "PX", 36)) {
                    a.mode = rd(u32, e, 4);
                    a.links = rd(u32, e, 12);
                    a.uid = rd(u32, e, 20);
                    a.gid = rd(u32, e, 28);
                } else if (try is(e, "PN", 20)) {
                    a.rdev = .{ rd(u32, e, 4), rd(u32, e, 12) };
                } else if (try is(e, "NM", 5)) {
                    // "." and "..", which are not needed.
                    if (e[4] & 6 != 0) continue;
                    const part = e[5..];
                    if (part.len > a.name.len - a.name_len) return error.Corrupt;
                    @memcpy(a.name[a.name_len..][0..part.len], part);
                    a.name_len += part.len;
                } else if (try is(e, "SL", 5)) {
                    try a.symlink(e[5..]);
                } else if (try is(e, "TF", 5)) {
                    const flags = e[4];
                    const size: usize = if (flags & 0x80 != 0) 17 else 7;
                    if (e.len < 5 + size * @popCount(flags & 0x7f)) return error.Corrupt;
                    if (flags & 2 == 0) continue;
                    const t = e[5 + size * (flags & 1) ..];
                    a.mtime = if (size == 17) f.longDate(t[0..17]) else f.shortDate(t[0..7]);
                } else if (try is(e, "CL", 12)) {
                    a.child = rd(u32, e, 4);
                } else if (try is(e, "RE", 4)) {
                    a.relocated = true;
                } else if (try is(e, "SF", 4) or try is(e, "ZF", 4)) {
                    a.unsupported = true;
                }
            }
            const n = next orelse return;
            if (n[1] >= f.sector or n[2] > f.sector - n[1]) return error.Corrupt;
            // Where it begins need not be a sector.
            const at = @as(u64, n[0]) * v.block + n[1];
            const in: usize = @intCast(at % f.sector);
            if (n[2] > f.sector - in or at > v.dev.size or n[2] > v.dev.size - at) return error.Corrupt;
            try v.load(v.areas, at - in);
            area = v.areas.data[in..][0..n[2]];
        }
        return error.Corrupt;
    }

    // --- directories

    pub fn root(v: *const Volume) Dir {
        return v.top;
    }

    /// No two directories share a byte, so together they have less than this.
    pub fn dirBytes(v: *const Volume) Error!u64 {
        return v.dev.size;
    }

    pub const Iterator = struct {
        v: *Volume,
        at: u64,
        end: u64,

        pub fn next(it: *Iterator) Error!?Node {
            const v = it.v;
            while (try v.record(&it.at, it.end)) |r| {
                const at = it.at;
                it.at += r.len;
                if (r.isDot() or r.flags & f.Flags.associated != 0) continue;
                var n: Node = .{
                    .kind = if (r.isDir()) .directory else .file,
                    .mode = 0o555,
                    .mtime = f.shortDate(&r.date),
                    .size = r.size,
                    .unsupported = r.unit != 0 or r.gap != 0,
                    .record = at,
                    .at = at,
                    .end = it.end,
                };
                const dir = .{ r.start(), r.size };
                try v.nameOf(&r, &n);
                if (v.tree == .rock_ridge) {
                    var a: Attributes = .{};
                    try v.attributes(r.system, &a);
                    if (a.relocated) continue;
                    if (a.name_len != 0) {
                        n.name_len = @intCast(a.name_len);
                        @memcpy(n.name_buf[0..a.name_len], a.name[0..a.name_len]);
                    }
                    if (a.child) |start| {
                        // What is said about it is in the directory itself.
                        const d = try v.childAt(start);
                        a = .{};
                        try v.attributes(d.system, &a);
                        n.kind = .directory;
                        n.mode = 0o555;
                        n.mtime = f.shortDate(&d.date);
                        n.dir = try v.dirAt(start, d.size);
                    } else if (n.isDir()) n.dir = try v.dirAt(dir[0], dir[1]);
                    try describe(&n, &a);
                } else if (n.isDir()) n.dir = try v.dirAt(dir[0], dir[1]);
                if (!unix.safeName(n.name())) return error.Corrupt;
                if (n.kind != .file and n.kind != .symlink) n.size = 0;
                if (r.flags & f.Flags.more != 0) {
                    if (n.kind != .file) return error.Corrupt;
                    try it.rest(&n);
                }
                return n;
            }
            return null;
        }

        /// The other records of a file that has several.
        fn rest(it: *Iterator, n: *Node) Error!void {
            var more = true;
            while (more) {
                // Without one more the file has no end.
                const r = try it.v.record(&it.at, it.end) orelse return error.Corrupt;
                if (r.isDir() or r.isDot()) return error.Corrupt;
                it.at += r.len;
                n.size += r.size;
                n.unsupported = n.unsupported or r.unit != 0 or r.gap != 0;
                more = r.flags & f.Flags.more != 0;
            }
        }
    };

    fn describe(n: *Node, a: *const Attributes) Error!void {
        if (a.mtime) |t| n.mtime = t;
        n.unsupported = n.unsupported or a.unsupported;
        const mode = a.mode orelse return;
        const kind = for (std.enums.values(Kind)) |k| {
            if (k.bits() == mode & 0o170000) break k;
        } else return error.Corrupt;
        if ((kind == .directory) != n.isDir()) return error.Corrupt;
        n.kind = kind;
        n.mode = @intCast(mode & 0o7777);
        n.links = a.links;
        n.uid = a.uid;
        n.gid = a.gid;
        if (kind == .symlink) n.size = a.target_len;
        if (kind == .block_device or kind == .char_device) {
            const major, const minor = a.rdev orelse .{ 0, 0 };
            // The halves are the two numbers, or those of the 64 bits that Linux has them in.
            n.rdev = if (major == 0 and minor > 0xff) minor else (minor & 0xff) | (major & 0xfff) << 8 | (minor & 0xfff00) << 12;
        }
    }

    /// The record that a directory has for itself.
    fn childAt(v: *Volume, start: u32) Error!f.Record {
        var at = @as(u64, start) * v.block;
        if (start == 0 or at >= v.dev.size) return error.Corrupt;
        const first = at;
        const r = try v.record(&at, @min(v.dev.size, at + f.sector)) orelse return error.Corrupt;
        if (at != first or !r.isDir() or !r.isDot() or r.start() != start) return error.Corrupt;
        return r;
    }

    fn nameOf(v: *const Volume, r: *const f.Record, n: *Node) Error!void {
        if (v.tree != .joliet) {
            var buf: [255]u8 = undefined;
            const s = f.plainName(&buf, r.name);
            @memcpy(n.name_buf[0..s.len], s);
            n.name_len = @intCast(s.len);
            return;
        }
        var units: [127]u16 = undefined;
        var len = r.name.len / 2;
        for (units[0..len], 0..) |*u, i| u.* = std.mem.readInt(u16, r.name[i * 2 ..][0..2], .big);
        // As Linux: without version 1, and without dots at the end.
        if (len > 2 and units[len - 2] == ';' and units[len - 1] == '1') len -= 2;
        while (len >= 2 and units[len - 1] == '.') len -= 1;
        n.name_len = @intCast(names.toUtf8(&n.name_buf, units[0..len]).len);
    }

    pub fn iterate(v: *Volume, d: Dir) Iterator {
        const at = d.start * v.block;
        return .{ .v = v, .at = at, .end = at + d.len };
    }

    pub fn find(v: *Volume, d: Dir, name: []const u8) Error!?Node {
        if (name.len > names.max_bytes) return error.NameTooLong;
        var it = v.iterate(d);
        while (try it.next()) |n| if (std.mem.eql(u8, n.name(), name)) return n;
        return null;
    }

    /// The directory at a path; "" and "/" are the root. Symbolic links are not followed.
    pub fn openDir(v: *Volume, path: []const u8) Error!Dir {
        var d = v.root();
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |step| {
            const n = try v.find(d, step) orelse return error.NotFound;
            d = try n.asDir();
        }
        return d;
    }

    /// The node at a path that is not the root.
    pub fn lookup(v: *Volume, path: []const u8) Error!Node {
        const p = try names.split(path);
        return try v.find(try v.openDir(p.parent), p.name) orelse error.NotFound;
    }

    // --- contents

    /// Where a symbolic link leads: any bytes at all. `buf` has room for `n.size`.
    pub fn target(v: *Volume, n: *const Node, buf: []u8) Error![]const u8 {
        if (n.kind != .symlink) return error.WrongKind;
        var at = n.record;
        const r = try v.record(&at, n.end) orelse return error.Corrupt;
        var a: Attributes = .{};
        try v.attributes(r.system, &a);
        if (a.target_len != n.size) return error.Corrupt;
        @memcpy(buf[0..a.target_len], a.target[0..a.target_len]);
        return buf[0..a.target_len];
    }

    /// Fills `buf` from `off` on; less only at the end of the file.
    pub fn read(v: *Volume, n: *Node, off: u64, buf: []u8) Error!usize {
        if (n.isDir()) return error.IsDirectory;
        if (n.kind != .file) return error.WrongKind;
        if (n.unsupported) return error.UnsupportedLayout;
        if (off >= n.size) return 0;
        if (off < n.off) {
            n.at = n.record;
            n.off = 0;
        }
        const len: usize = @intCast(@min(buf.len, n.size - off));
        var done: usize = 0;
        while (done < len) {
            const r = try v.record(&n.at, n.end) orelse return error.Corrupt;
            const in = off + done - n.off;
            if (in >= r.size) {
                n.at += r.len;
                n.off += r.size;
                continue;
            }
            const part: usize = @intCast(@min(len - done, r.size - in));
            const at = r.start() * v.block;
            if (at > v.dev.size or r.size > v.dev.size - at) return error.Corrupt;
            try v.dev.read(at + in, buf[done..][0..part]);
            done += part;
        }
        return len;
    }

    // --- extended attributes, which Linux does not look for here

    pub const Xattr = struct { name: []const u8, value: []const u8 };
    pub const Xattrs = struct {
        pub fn next(_: *Xattrs, _: Allocator) Error!?Xattr {
            return null;
        }
    };
    pub fn xattrs(_: *Volume, _: *const Node) Error!Xattrs {
        return .{};
    }
};
