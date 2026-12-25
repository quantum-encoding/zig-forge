//! What mount and umount share and what needs no operating system: fstab(5), mount
//! options, the kernel's lists of mounts, and telling file systems apart by their
//! first bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Flags of mount(2), from Linux's include/uapi/linux/mount.h.
pub const ms = struct {
    pub const rdonly: u32 = 1;
    pub const nosuid: u32 = 2;
    pub const nodev: u32 = 4;
    pub const noexec: u32 = 8;
    pub const synchronous: u32 = 16;
    pub const remount: u32 = 32;
    pub const mandlock: u32 = 64;
    pub const dirsync: u32 = 128;
    pub const nosymfollow: u32 = 256;
    pub const noatime: u32 = 1024;
    pub const nodiratime: u32 = 2048;
    pub const bind: u32 = 4096;
    pub const move: u32 = 8192;
    pub const rec: u32 = 16384;
    pub const silent: u32 = 32768;
    pub const unbindable: u32 = 1 << 17;
    pub const private: u32 = 1 << 18;
    pub const slave: u32 = 1 << 19;
    pub const shared: u32 = 1 << 20;
    pub const relatime: u32 = 1 << 21;
    pub const iversion: u32 = 1 << 23;
    pub const strictatime: u32 = 1 << 24;
    pub const lazytime: u32 = 1 << 25;

    /// Those that belong to one mount rather than to the file system.
    pub const per_mount = rdonly | nosuid | nodev | noexec | nosymfollow | noatime | nodiratime | relatime | strictatime;
    pub const atime = noatime | relatime | strictatime;
    pub const propagation = unbindable | private | slave | shared;
};

const Named = struct { []const u8, u32, bool };
/// Name, flags, and whether the name sets or clears them.
const named = [_]Named{
    .{ "ro", ms.rdonly, true },            .{ "rw", ms.rdonly, false },
    .{ "nosuid", ms.nosuid, true },        .{ "suid", ms.nosuid, false },
    .{ "nodev", ms.nodev, true },          .{ "dev", ms.nodev, false },
    .{ "noexec", ms.noexec, true },        .{ "exec", ms.noexec, false },
    .{ "sync", ms.synchronous, true },     .{ "async", ms.synchronous, false },
    .{ "dirsync", ms.dirsync, true },      .{ "remount", ms.remount, true },
    .{ "bind", ms.bind, true },            .{ "rbind", ms.bind | ms.rec, true },
    .{ "move", ms.move, true },            .{ "mand", ms.mandlock, true },
    .{ "nomand", ms.mandlock, false },     .{ "nosymfollow", ms.nosymfollow, true },
    .{ "symfollow", ms.nosymfollow, false }, .{ "noatime", ms.noatime, true },
    .{ "atime", ms.noatime, false },       .{ "nodiratime", ms.nodiratime, true },
    .{ "diratime", ms.nodiratime, false }, .{ "relatime", ms.relatime, true },
    .{ "norelatime", ms.relatime, false }, .{ "strictatime", ms.strictatime, true },
    .{ "nostrictatime", ms.strictatime, false }, .{ "lazytime", ms.lazytime, true },
    .{ "nolazytime", ms.lazytime, false }, .{ "iversion", ms.iversion, true },
    .{ "noiversion", ms.iversion, false }, .{ "silent", ms.silent, true },
    .{ "loud", ms.silent, false },         .{ "defaults", 0, true },
};

const changes = [_]struct { []const u8, u32 }{
    .{ "private", ms.private }, .{ "shared", ms.shared }, .{ "slave", ms.slave }, .{ "unbindable", ms.unbindable },
    .{ "rprivate", ms.private | ms.rec }, .{ "rshared", ms.shared | ms.rec },
    .{ "rslave", ms.slave | ms.rec },     .{ "runbindable", ms.unbindable | ms.rec },
};

/// The change of propagation that a word such as "rshared" stands for.
pub fn propagationOf(word: []const u8) ?u32 {
    for (changes) |c| if (std.mem.eql(u8, c[0], word)) return c[1];
    return null;
}

/// Splits options at commas, but not at those between double quotes.
pub const OptionIterator = struct {
    rest: []const u8,

    pub fn next(it: *OptionIterator) ?[]const u8 {
        while (it.rest.len > 0) {
            var quoted = false;
            var i: usize = 0;
            while (i < it.rest.len and (quoted or it.rest[i] != ',')) : (i += 1) {
                if (it.rest[i] == '"') quoted = !quoted;
            }
            const word = it.rest[0..i];
            it.rest = it.rest[@min(i + 1, it.rest.len)..];
            if (word.len > 0) return word;
        }
        return null;
    }
};

pub const Options = struct {
    set: u32 = 0,
    clear: u32 = 0,
    /// Changes of propagation, each a call of its own.
    propagation: [8]u32 = undefined,
    changes: usize = 0,
    /// What only the file system understands, with commas.
    data: []const u8 = "",
    noauto: bool = false,
    nofail: bool = false,
    netdev: bool = false,
    /// Permission bits for a missing mount point that is to be made.
    mkdir: ?u32 = null,
    /// An option that this program knows and cannot do, such as "loop".
    unsupported: ?[]const u8 = null,

    pub const Error = error{ OutOfMemory, BadMode, TooManyChanges };

    /// Later words win over earlier ones.
    pub fn parse(a: Allocator, text: []const u8) Error!Options {
        var o: Options = .{};
        var data: std.ArrayListUnmanaged(u8) = .empty;
        var it: OptionIterator = .{ .rest = text };
        words: while (it.next()) |w| {
            for (named) |n| if (std.mem.eql(u8, n[0], w)) {
                o.apply(n[1], n[2]);
                continue :words;
            };
            if (propagationOf(w)) |p| {
                if (o.changes == o.propagation.len) return error.TooManyChanges;
                o.propagation[o.changes] = p;
                o.changes += 1;
                continue;
            }
            const key = std.mem.sliceTo(w, '=');
            const value = if (key.len < w.len) w[key.len + 1 ..] else "";
            const is = struct {
                fn f(k: []const u8, list: []const []const u8) bool {
                    for (list) |x| if (std.mem.eql(u8, k, x)) return true;
                    return false;
                }
            }.f;
            if (is(key, &.{ "loop", "offset", "sizelimit", "encryption" }) or std.mem.startsWith(u8, key, "verity.")) {
                o.unsupported = w;
            } else if (is(key, &.{"noauto"})) {
                o.noauto = true;
            } else if (is(key, &.{"auto"})) {
                o.noauto = false;
            } else if (is(key, &.{"nofail"})) {
                o.nofail = true;
            } else if (is(key, &.{"_netdev"})) {
                o.netdev = true;
            } else if (is(key, &.{ "user", "users", "owner", "group" })) {
                // Meant for mounts by others than root, which this program does not do; the
                // restrictions that come with them hold all the same.
                o.apply(ms.nosuid | ms.nodev | if (key[0] == 'u') ms.noexec else 0, true);
            } else if (std.ascii.eqlIgnoreCase(key, "x-mount.mkdir")) {
                o.mkdir = if (value.len == 0) 0o755 else mode(value) orelse return error.BadMode;
            } else if (std.ascii.startsWithIgnoreCase(key, "x-mount.")) {
                // Asks for something: to go on without it would be wrong.
                o.unsupported = w;
            } else if (is(key, &.{ "nouser", "nousers", "noowner", "nogroup", "comment", "uhelper", "helper", "sw", "fail" }) or
                std.ascii.startsWithIgnoreCase(key, "x-"))
            {
                // For other programs.
            } else {
                if (data.items.len > 0) try data.append(a, ',');
                try data.appendSlice(a, w);
            }
        }
        o.data = data.items;
        return o;
    }

    fn apply(o: *Options, flags: u32, on: bool) void {
        if (on) {
            if (flags & ms.atime != 0) {
                o.set &= ~ms.atime;
                o.clear |= ms.atime;
            }
            o.set |= flags;
            o.clear &= ~flags;
        } else {
            o.set &= ~flags;
            o.clear |= flags;
        }
    }

    /// The flags a mount that has `now` gets.
    pub fn over(o: *const Options, now: u32) u32 {
        return now & ~o.clear | o.set;
    }

    /// Whether "ro" or "nosuid" and so on were asked for, one way or the other.
    pub fn changesMount(o: *const Options) bool {
        return (o.set | o.clear) & ms.per_mount != 0;
    }
};

/// Octal permission bits.
pub fn mode(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 5) return null;
    for (s) |c| if (c < '0' or c > '7') return null;
    const m = std.fmt.parseInt(u32, s, 8) catch return null;
    return if (m > 0o7777) null else m;
}

/// Whether `list` has the option `name`, with or without a value.
pub fn hasOption(list: []const u8, name: []const u8) bool {
    var it: OptionIterator = .{ .rest = list };
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, name)) return true;
        if (std.mem.startsWith(u8, w, name) and w[name.len] == '=') return true;
    }
    return false;
}

/// The test of -O: every word must be there, and one with "no" in front must not.
pub fn optionsMatch(list: []const u8, wanted: []const u8) bool {
    var it: OptionIterator = .{ .rest = wanted };
    while (it.next()) |w0| {
        const w = std.mem.trimStart(u8, w0, "+");
        const no = w0[0] != '+' and std.mem.startsWith(u8, w, "no");
        if (hasOption(list, if (no) w[2..] else w) == no) return false;
    }
    return true;
}

/// The test of -t: a list of types, or of types to leave out if it starts with "no".
pub fn typeMatches(kind: []const u8, wanted: []const u8) bool {
    const none = std.mem.startsWith(u8, wanted, "no");
    var it = std.mem.splitScalar(u8, if (none) wanted[2..] else wanted, ',');
    while (it.next()) |w| {
        // "noext4,novfat" is taken as "noext4,vfat".
        if (std.mem.eql(u8, w, kind) or none and std.mem.startsWith(u8, w, "no") and std.mem.eql(u8, w[2..], kind)) return !none;
        // "fuse" and "nfs" mean their kin as well.
        if (std.mem.startsWith(u8, kind, w) and kind.len > w.len and kind[w.len] == '.') return !none;
    }
    return none;
}

// ── fstab ───────────────────────────────────────────────────────────────────

pub const Line = struct {
    source: []const u8,
    target: []const u8,
    kind: []const u8,
    options: []const u8,
    /// Order of checking at start-up; 0 is never.
    pass: u32 = 0,

    pub fn isSwap(l: *const Line) bool {
        return std.mem.eql(u8, l.kind, "swap");
    }
};

/// Undo \040 and so on. Text without them is returned as it is.
pub fn unescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    const b = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        const code = if (s[i] == '\\' and i + 4 <= s.len) std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch null else null;
        if (code) |c| if (c != 0) {
            b[n] = c;
            i += 4;
            continue;
        };
        b[n] = s[i];
        i += 1;
    }
    return b[0..n];
}

pub const Fstab = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    number: usize = 0,

    pub fn init(text: []const u8) Fstab {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub const Error = error{ OutOfMemory, BadLine };

    /// The next entry. After `error.BadLine`, about line `number`, it can go on.
    pub fn next(f: *Fstab, a: Allocator) Error!?Line {
        while (f.lines.next()) |raw| {
            f.number += 1;
            const s = std.mem.trim(u8, raw, " \t\r");
            if (s.len == 0 or s[0] == '#') continue;
            var it = std.mem.tokenizeAny(u8, s, " \t");
            const source = it.next().?;
            const target = it.next() orelse return error.BadLine;
            const kind = it.next() orelse return error.BadLine;
            const options = it.next() orelse "defaults";
            const freq = it.next() orelse "0";
            const pass = it.next() orelse "0";
            _ = std.fmt.parseInt(u32, freq, 10) catch return error.BadLine;
            return .{
                .source = try unescape(a, source),
                .target = try unescape(a, target),
                .kind = try unescape(a, kind),
                .options = try unescape(a, options),
                .pass = std.fmt.parseInt(u32, pass, 10) catch return error.BadLine,
            };
        }
        return null;
    }
};

// ── What is mounted ─────────────────────────────────────────────────────────

pub const Mounted = struct {
    id: u64 = 0,
    parent: u64 = 0,
    /// major << 32 | minor; null in the short list.
    dev: ?u64 = null,
    /// The part of the file system that is seen here.
    root: []const u8 = "/",
    source: []const u8,
    target: []const u8,
    kind: []const u8,
    /// Options of this mount, and those of the file system.
    options: []const u8,
    super: []const u8 = "",

    /// The flags in `options`.
    pub fn flags(m: *const Mounted) u32 {
        var r: u32 = 0;
        var it: OptionIterator = .{ .rest = m.options };
        while (it.next()) |w| for (named) |n| if (std.mem.eql(u8, n[0], w) and n[2]) {
            r |= n[1];
        };
        if (r & ms.atime == 0) r |= ms.strictatime;
        return r & ms.per_mount;
    }

    /// Options as mount(8) lists them: read-only if either part is.
    pub fn writeOptions(m: *const Mounted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const ro = hasOption(m.options, "ro") or hasOption(m.super, "ro");
        try w.writeAll(if (ro) "ro" else "rw");
        for ([_][]const u8{ m.options, m.super }, 0..) |list, k| {
            var it: OptionIterator = .{ .rest = list };
            while (it.next()) |o| {
                if (std.mem.eql(u8, o, "ro") or std.mem.eql(u8, o, "rw")) continue;
                if (k == 1 and hasExactly(m.options, o)) continue;
                try w.writeByte(',');
                try w.writeAll(o);
            }
        }
    }
};

fn hasExactly(list: []const u8, word: []const u8) bool {
    var it: OptionIterator = .{ .rest = list };
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// A line of /proc/self/mountinfo:
/// "id parent major:minor root target options [tags] - type source options".
pub fn parseMountinfo(a: Allocator, l: []const u8) Allocator.Error!?Mounted {
    const dash = std.mem.indexOf(u8, l, " - ") orelse return null;
    var x = std.mem.splitScalar(u8, l[0..dash], ' ');
    var y = std.mem.splitScalar(u8, l[dash + 3 ..], ' ');
    const id = std.fmt.parseInt(u64, x.next().?, 10) catch return null;
    const parent = std.fmt.parseInt(u64, x.next() orelse return null, 10) catch return null;
    var dev = std.mem.splitScalar(u8, x.next() orelse return null, ':');
    const major = std.fmt.parseInt(u32, dev.next().?, 10) catch return null;
    const minor = std.fmt.parseInt(u32, dev.next() orelse return null, 10) catch return null;
    const root = x.next() orelse return null;
    const target = x.next() orelse return null;
    const options = x.next() orelse return null;
    const kind = y.next() orelse return null;
    const source = y.next() orelse return null;
    return .{
        .id = id,
        .parent = parent,
        .dev = @as(u64, major) << 32 | minor,
        .root = try unescape(a, root),
        .target = try unescape(a, target),
        .options = options,
        .kind = try unescape(a, kind),
        .source = if (source.len == 0) "none" else try unescape(a, source),
        .super = try unescape(a, y.next() orelse ""),
    };
}

/// A line of /proc/mounts: "source target type options 0 0".
pub fn parseMounts(a: Allocator, l: []const u8) Allocator.Error!?Mounted {
    var x = std.mem.splitScalar(u8, l, ' ');
    const source = x.next().?;
    const target = x.next() orelse return null;
    const kind = x.next() orelse return null;
    const options = x.next() orelse return null;
    return .{
        .source = try unescape(a, source),
        .target = try unescape(a, target),
        .kind = try unescape(a, kind),
        .options = try unescape(a, options),
    };
}

// ── Which file system ───────────────────────────────────────────────────────

/// How much of a device `probe` wants to see.
pub const probe_len = 0x10000 + 4096;

pub const Found = struct {
    kind: []const u8,
    label: [128]u8 = undefined,
    label_len: usize = 0,
    /// As in fstab's UUID=.
    uuid: [36]u8 = undefined,
    uuid_len: usize = 0,

    pub fn labelText(f: *const Found) []const u8 {
        return f.label[0..f.label_len];
    }
    pub fn uuidText(f: *const Found) []const u8 {
        return f.uuid[0..f.uuid_len];
    }

    fn setLabel(f: *Found, s: []const u8, fill: u8) void {
        const n = std.mem.trimEnd(u8, std.mem.sliceTo(s, 0), &.{fill});
        f.label_len = @min(n.len, f.label.len);
        @memcpy(f.label[0..f.label_len], n[0..f.label_len]);
    }
    fn setUuid(f: *Found, b: *const [16]u8) void {
        const s = std.fmt.bufPrint(&f.uuid, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] }) catch unreachable;
        f.uuid_len = s.len;
    }
    fn setSerial(f: *Found, b: *const [4]u8) void {
        const s = std.fmt.bufPrint(&f.uuid, "{X:0>2}{X:0>2}-{X:0>2}{X:0>2}", .{ b[3], b[2], b[1], b[0] }) catch unreachable;
        f.uuid_len = s.len;
    }
};

/// Tell a file system by the start of its device. `b` may be shorter than `probe_len`.
pub fn probe(b: []const u8) ?Found {
    const at = struct {
        b: []const u8,
        fn is(x: @This(), off: usize, magic: []const u8) bool {
            return x.b.len >= off + magic.len and std.mem.eql(u8, x.b[off..][0..magic.len], magic);
        }
        fn u32le(x: @This(), off: usize) u32 {
            return std.mem.readInt(u32, x.b[off..][0..4], .little);
        }
    }{ .b = b };
    if (b.len >= 2048 and at.is(1024 + 56, "\x53\xef")) {
        const compat = at.u32le(1024 + 92);
        const incompat = at.u32le(1024 + 96);
        const ro_compat = at.u32le(1024 + 100);
        // The journal of another file system.
        if (incompat & 8 != 0) return null;
        // Features that ext3 does not know: all but filetype, recover and meta_bg; and
        // all but sparse_super, large_file and btree_dir.
        const four = incompat & ~@as(u32, 0x2 | 0x4 | 0x10) != 0 or ro_compat & ~@as(u32, 0x1 | 0x2 | 0x4) != 0;
        var f: Found = .{ .kind = if (four) "ext4" else if (compat & 4 != 0) "ext3" else "ext2" };
        f.setUuid(b[1024 + 104 ..][0..16]);
        f.setLabel(b[1024 + 120 ..][0..16], 0);
        return f;
    }
    if (at.is(0, "XFSB") and b.len >= 512) {
        var f: Found = .{ .kind = "xfs" };
        f.setUuid(b[32..48]);
        f.setLabel(b[108..120], 0);
        return f;
    }
    if (at.is(0x10040, "_BHRfS_M") and b.len >= 0x10000 + 0x12b + 128) {
        var f: Found = .{ .kind = "btrfs" };
        f.setUuid(b[0x10020..0x10030]);
        f.setLabel(b[0x1012b..][0..128], 0);
        return f;
    }
    if (at.is(0, "hsqs")) return .{ .kind = "squashfs" };
    if (at.is(1024, "\xe2\xe1\xf5\xe0")) return .{ .kind = "erofs" };
    if (at.is(32769, "CD001")) return .{ .kind = "iso9660" };
    if (at.is(3, "EXFAT   ")) {
        var f: Found = .{ .kind = "exfat" };
        if (b.len >= 104) f.setSerial(b[100..104]);
        return f;
    }
    if (at.is(3, "NTFS    ")) return .{ .kind = "ntfs3" };
    if (b.len >= 512 and at.is(510, "\x55\xaa")) {
        const large = at.is(82, "FAT32   ");
        if (large or at.is(54, "FAT12   ") or at.is(54, "FAT16   ")) {
            var f: Found = .{ .kind = "vfat" };
            const o: usize = if (large) 67 else 39;
            f.setSerial(b[o..][0..4]);
            if (!std.mem.eql(u8, b[o + 4 ..][0..11], "NO NAME    ")) f.setLabel(b[o + 4 ..][0..11], ' ');
            return f;
        }
    }
    return null;
}

test {
    _ = @import("mnt_test.zig");
}
