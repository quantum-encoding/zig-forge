//! Makes ISO 9660 images with Rock Ridge, Joliet and El Torito. Files go to the device as they
//! come; what the image knows about them is kept in memory and written by `finish`.
//!
//! Directories come before the contents of files, and what Rock Ridge has no room for in a record
//! right behind its directory: libarchive reads no other order. How much room they need is known
//! at the end. `Options.reserve` says it before; without it `finish` moves the contents.
//!
//! A reader needs only the first 512 bytes of the primary descriptor to find everything else.
//! They are the last thing written, after a flush, so whatever a power cut leaves is either the
//! whole image or none.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("iso_format.zig");
const unix = @import("squashfs_format.zig");
const Output = @import("output.zig").Output;
const wr = @import("bytes.zig").wr;
const rd = @import("bytes.zig").rd;
const Allocator = std.mem.Allocator;
const Kind = unix.Kind;

pub const Error = device.Error || Allocator.Error || error{
    BadOption,
    BadName,
    NameTooLong,
    /// Two files in one directory have the same name. Only `finish` notices.
    AlreadyExists,
    NotDirectory,
    IsDirectory,
    /// More than the format has numbers for, or the device has room for.
    TooBig,
    ReadFailed,
};

pub const Options = struct {
    /// Up to 32 characters; those that cannot be in a label become "_".
    label: []const u8 = "CDROM",
    /// When the image was made, since 1970.
    time: u32 = 0,
    joliet: bool = true,
    /// Bytes for everything but the contents of files, as `measure` gives them.
    reserve: u64 = 0,
};

pub const Meta = struct {
    /// Permissions, with set-ID and sticky bits.
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: u32 = 0,
};

pub const Id = enum(u32) { root = 0, _ };

pub const Platform = enum(u8) { x86 = 0, efi = 0xef };

pub const BootOptions = struct {
    platform: Platform = .x86,
    /// How much of the file x86 loads, in units of 512 bytes. EFI is told the size of the file.
    sectors: u16 = 4,
    /// ISOLINUX and GRUB want to find in bytes 8 to 64 of the file where it is. The image gets a
    /// copy of the file with that, in the place of the file.
    info_table: bool = false,
};

/// The largest part of a file that ends at the end of a sector.
const max_part = 0xfffff800;
/// Four descriptors come first.
const first_data = 20;
const max_boots = 31;

const Data = struct { start: u32 = 0, size: u64 = 0 };

const Node = struct {
    kind: Kind,
    meta: Meta,
    links: u32 = 0,
    data: Data = .{},
    rdev: u32 = 0,
    target: []const u8 = "",
    // Known in `finish`.
    parent: u32 = 0,
    subdirs: u32 = 0,
};

const Entry = struct { dir: u32, node: u32, name: []const u8 };
const Boot = struct { node: Id, o: BootOptions, sum: u32 = 0 };

/// A record of a directory.
const Row = struct {
    dir: u32,
    node: u32,
    name: []const u8,
    /// With the version.
    id: []const u8,
    /// Without, in the units it is sorted by.
    key: []const u16,
    /// Rock Ridge.
    system: []const u8 = "",
};

/// A directory in one of the two trees, in the order of the path table.
const Dir = struct {
    node: u32,
    /// The place of the one above it in this order.
    up: u32,
    id: []const u8,
    first: usize,
    count: usize,
    start: u32 = 0,
    size: u32 = 0,
    /// Rock Ridge, of the directory itself.
    system: []const u8 = "",
    /// Where Rock Ridge goes on, from the sector behind the records.
    areas: []const u8 = "",
    /// The entries that lead there, which count blocks from the first of them.
    links: []const []u8 = &.{},
};

const Tree = struct {
    joliet: bool,
    rows: []Row,
    dirs: []Dir,
    /// By node.
    place: []u32,
    table_size: u32 = 0,
    /// Two of them, one after the other.
    table: u32 = 0,
};

fn sectors(size: u64) u64 {
    return (size + f.sector - 1) / f.sector;
}

fn both(comptime T: type, b: []u8, at: usize, x: T) void {
    wr(T, b, at, x);
    std.mem.writeInt(T, b[at + @sizeOf(T) ..][0..@sizeOf(T)], x, .big);
}

const Moment = struct {
    year: u16,
    rest: [5]u8,

    fn from(seconds: u32) Moment {
        const e: std.time.epoch.EpochSeconds = .{ .secs = seconds };
        const y = e.getEpochDay().calculateYearDay();
        const m = y.calculateMonthDay();
        const d = e.getDaySeconds();
        return .{ .year = y.year, .rest = .{ m.month.numeric(), m.day_index + 1, d.getHoursIntoDay(), d.getMinutesIntoHour(), d.getSecondsIntoMinute() } };
    }
};

fn shortDate(seconds: u32) [7]u8 {
    const m: Moment = .from(seconds);
    return [_]u8{@intCast(m.year - 1900)} ++ m.rest ++ [_]u8{0};
}

fn longDate(seconds: u32) [17]u8 {
    const m: Moment = .from(seconds);
    var out: [17]u8 = @splat('0');
    out[16] = 0;
    _ = std.fmt.bufPrint(&out, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}", .{ m.year, m.rest[0], m.rest[1], m.rest[2], m.rest[3], m.rest[4] }) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE 14 digits up to the year 2106
    return out;
}

/// Entries of a system use area, which go on elsewhere once the record is full.
const System = struct {
    a: Allocator,
    /// The bytes that the record has for it.
    room: usize,
    more: *More,
    here: std.ArrayList(u8) = .empty,
    entries: std.ArrayList([]const u8) = .empty,

    const ce_len = 28;

    /// Of one directory.
    const More = struct { areas: std.ArrayList(u8) = .empty, here: std.ArrayList([]u8) = .empty, there: std.ArrayList(usize) = .empty };

    fn add(s: *System, sig: *const [2]u8, body: []const []const u8) Error!void {
        const a = s.a;
        var e: std.ArrayList(u8) = .empty;
        try e.appendSlice(a, sig);
        try e.appendSlice(a, &.{ 0, 1 });
        for (body) |x| try e.appendSlice(a, x);
        e.items[2] = @intCast(e.items.len);
        try s.entries.append(a, e.items);
    }

    fn meta(s: *System, n: *const Node) Error!void {
        var x: [32]u8 = undefined;
        both(u32, &x, 0, n.kind.bits() | n.meta.mode);
        both(u32, &x, 8, if (n.kind == .directory) 2 +| n.subdirs else n.links);
        both(u32, &x, 16, n.meta.uid);
        both(u32, &x, 24, n.meta.gid);
        try s.add("PX", &.{&x});
        // Modified, read, and changed.
        const t = shortDate(n.meta.mtime);
        try s.add("TF", &.{ "\x0e", &t, &t, &t });
        if (n.kind == .block_device or n.kind == .char_device) {
            // libarchive wants the whole number in the second half. Linux takes it from there too,
            // if there is a major number and the minor one has 8 bits.
            const major, const minor = .{ n.rdev >> 8 & 0xfff, (n.rdev & 0xff) | (n.rdev >> 12 & 0xfff00) };
            const whole = major != 0 and minor <= 0xff;
            both(u32, &x, 0, if (whole) 0 else major);
            both(u32, &x, 8, if (whole) n.rdev else minor);
            try s.add("PN", &.{x[0..16]});
        }
    }

    fn name(s: *System, text: []const u8) Error!void {
        var rest = text;
        while (true) {
            const n = @min(rest.len, 250);
            const more = n != rest.len;
            try s.add("NM", &.{ if (more) "\x01" else "\x00", rest[0..n] });
            rest = rest[n..];
            if (!more) return;
        }
    }

    /// Of components in one entry.
    const entry_len = 250;

    fn symlink(s: *System, target: []const u8) Error!void {
        var list: std.ArrayList(u8) = .empty;
        var rest = target;
        var first = true;
        while (true) : (first = false) {
            const cut = std.mem.indexOfScalar(u8, rest, '/');
            const step = rest[0 .. cut orelse rest.len];
            if (first and step.len == 0 and cut != null) {
                try s.component(&list, 8, "");
                rest = rest[1..];
                if (rest.len == 0) break;
                continue;
            }
            if (std.mem.eql(u8, step, ".")) {
                try s.component(&list, 2, "");
            } else if (std.mem.eql(u8, step, "..")) {
                try s.component(&list, 4, "");
            } else {
                var part = step;
                while (true) {
                    // Every entry is filled: Linux counts one that ends with the root wrong.
                    const room = if (list.items.len + 3 <= entry_len) entry_len - 2 - list.items.len else entry_len - 2;
                    const n = @min(part.len, room);
                    try s.component(&list, @intFromBool(n != part.len), part[0..n]);
                    part = part[n..];
                    if (part.len == 0) break;
                }
            }
            rest = rest[(cut orelse break) + 1 ..];
        }
        try s.add("SL", &.{ "\x00", list.items });
    }

    fn component(s: *System, list: *std.ArrayList(u8), flags: u8, text: []const u8) Error!void {
        if (list.items.len + 2 + text.len > entry_len) {
            // The next entry goes on with it.
            try s.add("SL", &.{ "\x01", list.items });
            list.clearRetainingCapacity();
        }
        const a = s.a;
        try list.appendSlice(a, &.{ flags, @intCast(text.len) });
        try list.appendSlice(a, text);
    }

    /// What goes into the record. The rest is put behind `Builder.areas`.
    fn finish(s: *System) Error![]const u8 {
        const a = s.a;
        const areas = &s.more.areas;
        var left: usize = 0;
        for (s.entries.items) |e| left += e.len;
        var i: usize = 0;
        while (i < s.entries.items.len and (left <= s.room - s.here.items.len or s.entries.items[i].len + ce_len <= s.room - s.here.items.len)) : (i += 1) {
            try s.here.appendSlice(a, s.entries.items[i]);
            left -= s.entries.items[i].len;
        }
        // Where the entry goes that says how long the area is.
        var ce: ?usize = null;
        while (left != 0) {
            const in = areas.items.len % f.sector;
            // An area is in one sector.
            if (left > f.sector - in) try areas.appendNTimes(a, 0, (f.sector - in) % f.sector);
            const at = areas.items.len;
            var room: usize = f.sector - at % f.sector;
            const whole = left <= room;
            const next = i;
            while (i < s.entries.items.len and (whole or s.entries.items[i].len + ce_len <= room)) : (i += 1) room -= s.entries.items[i].len;
            var len: usize = 0;
            for (s.entries.items[next..i]) |e| len += e.len;
            left -= len;
            if (left != 0) len += ce_len;
            var x: [ce_len]u8 = undefined;
            x[0..4].* = "CE\x1c\x01".*;
            both(u32, &x, 4, @intCast(at / f.sector));
            both(u32, &x, 12, @intCast(at % f.sector));
            both(u32, &x, 20, @intCast(len));
            if (ce) |c| {
                @memcpy(areas.items[c..][0..ce_len], &x);
                try s.more.there.append(a, c);
            } else {
                try s.here.appendSlice(a, &x);
                try s.more.here.append(a, s.here.items[s.here.items.len - ce_len ..]);
            }
            for (s.entries.items[next..i]) |e| try areas.appendSlice(a, e);
            if (left != 0) {
                ce = areas.items.len;
                try areas.appendNTimes(a, 0, ce_len);
            }
        }
        return s.here.items;
    }
};

pub const Builder = struct {
    gpa: Allocator,
    dev: device.Device,
    options: Options,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    boots: std.ArrayList(Boot) = .empty,
    out: Output,
    /// Nothing is written: this is only for the size.
    dry: bool = false,
    /// What the directories in the root say about it.
    above: []const u8 = "",

    /// `root`: of the directory that everything is in. The device is changed from here on, and
    /// holds no image until `finish` is done.
    pub fn init(gpa: Allocator, dev: device.Device, root: Meta, options: Options) Error!Builder {
        const reserve = std.mem.alignForward(u64, options.reserve, Output.chunk);
        if (options.label.len > 32 or options.reserve > 1 << 43) return error.BadOption;
        if (dev.size < first_data * f.sector + reserve) return error.TooBig;
        var b: Builder = .{
            .gpa = gpa,
            .dev = dev,
            .options = options,
            .arena = .init(gpa),
            .out = try .init(gpa, dev, first_data * f.sector + reserve),
        };
        errdefer b.deinit();
        b.options.label = try b.arena.allocator().dupe(u8, options.label);
        _ = try b.node(.directory, root);
        // Whatever image was here is none before anything of it is overwritten.
        try dev.zero(0, 512);
        try dev.zero(f.first_descriptor * f.sector, 512);
        try dev.flush();
        try dev.zero(0, first_data * f.sector);
        return b;
    }

    /// To find out what to reserve. Add everything as if for an image, but files with `addSized`,
    /// and then call `measure`. `options.joliet` has to be what it will be.
    pub fn initDry(gpa: Allocator, options: Options) Error!Builder {
        const nothing: device.Device = .{ .ptr = undefined, .vtable = undefined, .size = 0 };
        var b: Builder = .{ .gpa = gpa, .dev = nothing, .options = options, .arena = .init(gpa), .out = try .init(gpa, nothing, 0), .dry = true };
        errdefer b.deinit();
        _ = try b.node(.directory, .{ .mode = 0 });
        return b;
    }

    pub fn addSized(b: *Builder, dir: Id, name: []const u8, m: Meta, size: u64) Error!Id {
        std.debug.assert(b.dry);
        try b.allowed(dir, name);
        const n = try b.node(.file, m);
        b.nodes.items[@intFromEnum(n)].data.size = size;
        try b.enter(dir, name, n);
        return n;
    }

    /// Bytes for `Options.reserve`, with room for a boot catalog. Nothing can be added afterwards.
    pub fn measure(b: *Builder) Error!u64 {
        var all: [2]Tree = undefined;
        return try b.plan(&all) * f.sector + f.sector;
    }

    pub fn deinit(b: *Builder) void {
        b.arena.deinit();
        b.nodes.deinit(b.gpa);
        b.entries.deinit(b.gpa);
        b.boots.deinit(b.gpa);
        b.out.deinit(b.gpa);
        b.* = undefined;
    }

    // --- what is in the image

    fn node(b: *Builder, kind: Kind, m: Meta) Error!Id {
        if (b.nodes.items.len == std.math.maxInt(u32)) return error.TooBig;
        var n: Node = .{ .kind = kind, .meta = m };
        n.meta.mode &= 0o7777;
        try b.nodes.append(b.gpa, n);
        return @enumFromInt(b.nodes.items.len - 1);
    }

    fn enter(b: *Builder, dir: Id, name: []const u8, n: Id) Error!void {
        const kept = try b.arena.allocator().dupe(u8, name);
        try b.entries.append(b.gpa, .{ .dir = @intFromEnum(dir), .node = @intFromEnum(n), .name = kept });
        b.nodes.items[@intFromEnum(n)].links += 1;
    }

    fn allowed(b: *const Builder, dir: Id, name: []const u8) Error!void {
        if (b.nodes.items[@intFromEnum(dir)].kind != .directory) return error.NotDirectory;
        if (name.len > 255) return error.NameTooLong;
        if (!unix.safeName(name)) return error.BadName;
    }

    pub fn addDir(b: *Builder, dir: Id, name: []const u8, m: Meta) Error!Id {
        try b.allowed(dir, name);
        const n = try b.node(.directory, m);
        b.nodes.items[@intFromEnum(n)].parent = @intFromEnum(dir);
        try b.enter(dir, name, n);
        return n;
    }

    /// Everything that `src` has. After an error the image may have the file, but not the name.
    pub fn addFile(b: *Builder, dir: Id, name: []const u8, m: Meta, src: *std.Io.Reader) Error!Id {
        try b.allowed(dir, name);
        const data = try b.contents(src);
        const n = try b.node(.file, m);
        b.nodes.items[@intFromEnum(n)].data = data;
        try b.enter(dir, name, n);
        return n;
    }

    pub fn addSymlink(b: *Builder, dir: Id, name: []const u8, m: Meta, target: []const u8) Error!Id {
        try b.allowed(dir, name);
        // Linux reads no more than a page of 4 KiB, with a zero behind it.
        if (target.len > 4095) return error.NameTooLong;
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.BadName;
        const kept = try b.arena.allocator().dupe(u8, target);
        const n = try b.node(.symlink, m);
        b.nodes.items[@intFromEnum(n)].target = kept;
        try b.enter(dir, name, n);
        return n;
    }

    /// A device, pipe or socket. `rdev` is for devices, as `iso.Node.rdev` has it.
    pub fn addSpecial(b: *Builder, dir: Id, name: []const u8, m: Meta, kind: Kind, rdev: u32) Error!Id {
        try b.allowed(dir, name);
        switch (kind) {
            .block_device, .char_device, .fifo, .socket => {},
            .directory, .file, .symlink => return error.BadOption,
        }
        const n = try b.node(kind, m);
        b.nodes.items[@intFromEnum(n)].rdev = rdev;
        try b.enter(dir, name, n);
        return n;
    }

    /// Another name for something that is not a directory.
    pub fn addLink(b: *Builder, dir: Id, name: []const u8, to: Id) Error!void {
        try b.allowed(dir, name);
        if (b.nodes.items[@intFromEnum(to)].kind == .directory) return error.IsDirectory;
        try b.enter(dir, name, to);
    }

    /// Let a machine start from a file, without the emulation of a disk. The first one is what it
    /// takes by itself.
    pub fn addBoot(b: *Builder, file: Id, o: BootOptions) Error!void {
        const n = &b.nodes.items[@intFromEnum(file)];
        if (n.kind != .file or n.data.size == 0 or b.boots.items.len == max_boots) return error.BadOption;
        if (o.info_table) {
            if (n.data.size < 64 or n.data.size > std.math.maxInt(u32)) return error.BadOption;
            return b.boots.append(b.gpa, .{ .node = file, .o = o, .sum = try b.sumOf(n.data) });
        }
        try b.boots.append(b.gpa, .{ .node = file, .o = o });
    }

    /// The sum of all numbers behind the table; zeros are behind the end.
    fn sumOf(b: *Builder, from: Data) Error!u32 {
        const buf = try b.gpa.alloc(u8, 1 << 16);
        defer b.gpa.free(buf);
        var sum: u32 = 0;
        var at: u64 = 64;
        while (at < from.size) {
            const part = buf[0..@intCast(@min(buf.len, from.size - at))];
            try b.out.read(@as(u64, from.start) * f.sector + at, part);
            var i: usize = 0;
            while (i < part.len) : (i += 4) {
                var four: [4]u8 = @splat(0);
                const n = @min(4, part.len - i);
                @memcpy(four[0..n], part[i..][0..n]);
                sum +%= rd(u32, &four, 0);
            }
            at += part.len;
        }
        return sum;
    }

    fn contents(b: *Builder, src: *std.Io.Reader) Error!Data {
        const start = b.out.pos();
        var d: Data = .{ .start = std.math.cast(u32, start / f.sector) orelse return error.TooBig };
        const buf = try b.gpa.alloc(u8, 1 << 16);
        defer b.gpa.free(buf);
        errdefer b.out.rewind(start) catch {};
        while (true) {
            const n = src.readSliceShort(buf) catch return error.ReadFailed;
            if (n == 0) break;
            try b.out.put(buf[0..n]);
            d.size += n;
        }
        if (d.size == 0) return .{};
        try b.out.pad(f.sector);
        return d;
    }

    // --- names

    /// A name that no other in the directory has, not even with other letters.
    fn unique(b: *Builder, taken: *std.StringHashMapUnmanaged(u32), dir: u32, base: []const u16, ext: []const u16, max: usize) Error![]const u16 {
        const a = b.arena.allocator();
        var number: u32 = 0;
        var plain: []const u8 = undefined;
        while (true) : (number += 1) {
            var digits: [12]u8 = undefined;
            const tail = if (number == 0) "" else std.fmt.bufPrint(&digits, "{d}", .{number}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE a u32 has 10 digits
            const dot = @intFromBool(ext.len != 0);
            var keep = @min(base.len, max - ext.len - dot - tail.len);
            // Not half a character.
            if (keep != 0 and keep < base.len and base[keep - 1] & 0xfc00 == 0xd800) keep -= 1;
            const out = try a.alloc(u16, keep + tail.len + dot + ext.len);
            @memcpy(out[0..keep], base[0..keep]);
            for (out[keep..][0..tail.len], tail) |*o, c| o.* = c;
            if (dot != 0) out[keep + tail.len] = '.';
            @memcpy(out[out.len - ext.len ..], ext);
            const key = try a.alloc(u8, 4 + out.len * 2);
            wr(u32, key, 0, dir);
            for (out, 0..) |u, i| wr(u16, key, 4 + i * 2, names.up(u));
            const slot = try taken.getOrPut(a, key);
            if (!slot.found_existing) {
                slot.value_ptr.* = 0;
                // The next one with this name goes on from here.
                if (number != 0) taken.getPtr(plain).?.* = number;
                return out;
            }
            if (number == 0) {
                plain = key;
                number = slot.value_ptr.*;
            }
        }
    }

    /// Units that a name can have there, and where its last part begins.
    fn units(a: Allocator, name: []const u8, joliet: bool) Error!struct { []u16, usize } {
        var out: std.ArrayList(u16) = .empty;
        var dot: usize = 0;
        var i: usize = 0;
        while (i < name.len) {
            const len = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
            const s = name[i..@min(name.len, i + len)];
            const c: u21 = (if (s.len == len) std.unicode.utf8Decode(s) catch null else null) orelse {
                try out.append(a, '_');
                i += 1;
                continue;
            };
            i += len;
            if (c == '.' and i != name.len and out.items.len != 0) dot = out.items.len + 1;
            if (joliet) {
                if (c < 0x20 or c == 0x7f or (c < 0x80 and std.mem.indexOfScalar(u8, "*/:;?\\", @intCast(c)) != null) or (c == '.' and i == name.len)) {
                    try out.append(a, '_');
                } else if (c < 0x10000) {
                    try out.append(a, @intCast(c));
                } else try out.appendSlice(a, &.{ @intCast(0xd800 + (c - 0x10000 >> 10)), @intCast(0xdc00 + (c - 0x10000 & 0x3ff)) });
            } else try out.append(a, if (c < 0x80 and std.ascii.isAlphanumeric(@intCast(c))) std.ascii.toUpper(@intCast(c)) else '_');
        }
        return .{ out.items, dot };
    }

    fn row(b: *Builder, taken: *std.StringHashMapUnmanaged(u32), e: Entry, joliet: bool) Error!Row {
        const a = b.arena.allocator();
        const is_dir = b.nodes.items[e.node].kind == .directory;
        const text, const dot = try units(a, e.name, joliet);
        var base = text;
        var ext: []u16 = &.{};
        const longest: usize = if (joliet) 20 else 8;
        if (!is_dir and dot != 0) {
            base = text[0 .. dot - 1];
            ext = text[dot..];
            if (ext.len > longest) {
                // Too long to be a type: part of the name, or cut off.
                if (joliet) {
                    base = text;
                    ext = &.{};
                } else ext = ext[0..longest];
            }
        }
        // 103 leaves room in the record for the version. Without Joliet it is level 2.
        const key = try b.unique(taken, e.dir, base, ext, if (joliet) 103 else 30);
        const version: []const u8 = if (is_dir) "" else if (joliet or ext.len != 0) ";1" else ".;1";
        const id = try a.alloc(u8, (key.len + version.len) * if (joliet) @as(usize, 2) else 1);
        if (joliet) {
            for (key, 0..) |u, i| std.mem.writeInt(u16, id[i * 2 ..][0..2], u, .big);
            for (version, key.len..) |c, i| std.mem.writeInt(u16, id[i * 2 ..][0..2], c, .big);
        } else {
            for (id[0..key.len], key) |*o, u| o.* = @intCast(u);
            @memcpy(id[key.len..], version);
        }
        return .{ .dir = e.dir, .node = e.node, .name = e.name, .id = id, .key = key };
    }

    /// A dot is before every other character, as a name ends there.
    fn before(_: void, x: Row, y: Row) bool {
        if (x.dir != y.dir) return x.dir < y.dir;
        for (x.key[0..@min(x.key.len, y.key.len)], y.key[0..@min(x.key.len, y.key.len)]) |p, q| {
            if (p != q) return p == '.' or (q != '.' and p < q);
        }
        return x.key.len < y.key.len;
    }

    // --- the end

    fn tree(b: *Builder, joliet: bool) Error!Tree {
        const a = b.arena.allocator();
        const nodes = b.nodes.items;
        var rows: std.ArrayList(Row) = .empty;
        var taken: std.StringHashMapUnmanaged(u32) = .empty;
        for (b.entries.items) |e| {
            // Joliet has nothing but files and directories.
            if (joliet and nodes[e.node].kind != .directory and nodes[e.node].kind != .file) continue;
            try rows.append(a, try b.row(&taken, e, joliet));
        }
        std.mem.sort(Row, rows.items, {}, before);
        const first = try a.alloc([2]usize, nodes.len);
        @memset(first, .{ 0, 0 });
        for (rows.items, 0..) |r, i| {
            if (first[r.dir][1] == 0) first[r.dir][0] = i;
            first[r.dir][1] += 1;
        }
        // Level by level, and in each by the directory above and the name.
        const place = try a.alloc(u32, nodes.len);
        var dirs: std.ArrayList(Dir) = .empty;
        try dirs.append(a, .{ .node = 0, .up = 0, .id = "\x00", .first = first[0][0], .count = first[0][1] });
        place[0] = 0;
        var i: usize = 0;
        while (i < dirs.items.len) : (i += 1) {
            const d = dirs.items[i];
            for (rows.items[d.first..][0..d.count]) |r| if (nodes[r.node].kind == .directory) {
                place[r.node] = @intCast(dirs.items.len);
                try dirs.append(a, .{ .node = r.node, .up = @intCast(i), .id = r.id, .first = first[r.node][0], .count = first[r.node][1] });
            };
        }
        // The path table counts with 16 bits.
        if (dirs.items.len > std.math.maxInt(u16)) return error.TooBig;
        return .{ .joliet = joliet, .rows = rows.items, .dirs = dirs.items, .place = place };
    }

    /// How long a record is without its system use area.
    fn recordLen(id: usize) usize {
        return f.Record.min_len + id + @intFromBool(id % 2 == 0);
    }

    /// Rock Ridge for everything in the tree.
    fn rockRidge(b: *Builder, t: *Tree) Error!void {
        const a = b.arena.allocator();
        const nodes = b.nodes.items;
        for (t.dirs, 0..) |*d, i| {
            var more: System.More = .{};
            var s: System = .{ .a = a, .room = 254 - recordLen(1), .more = &more };
            if (i == 0) try s.add("SP", &.{"\xbe\xef\x00"});
            try s.meta(&nodes[d.node]);
            if (i == 0) {
                const text = [_][]const u8{
                    "RRIP_1991A",
                    "THE ROCK RIDGE INTERCHANGE PROTOCOL PROVIDES SUPPORT FOR POSIX FILE SYSTEM SEMANTICS",
                    "PLEASE CONTACT DISC PUBLISHER FOR SPECIFICATION SOURCE.  SEE PUBLISHER IDENTIFIER IN PRIMARY VOLUME DESCRIPTOR FOR CONTACT INFORMATION.",
                };
                try s.add("ER", &.{ &.{ text[0].len, text[1].len, text[2].len, 1 }, text[0], text[1], text[2] });
                // This has room in the record.
                var x: System = .{ .a = a, .room = 254 - recordLen(1), .more = &more };
                try x.meta(&nodes[0]);
                b.above = try x.finish();
            }
            d.system = try s.finish();
            for (t.rows[d.first..][0..d.count]) |*r| {
                const n = &nodes[r.node];
                // The length of a record is even.
                var x: System = .{ .a = a, .room = 254 - recordLen(r.id.len), .more = &more };
                try x.meta(n);
                try x.name(r.name);
                if (n.kind == .symlink) try x.symlink(n.target);
                r.system = try x.finish();
            }
            d.areas = more.areas.items;
            for (more.there.items) |at| try more.here.append(a, more.areas.items[at..][0..System.ce_len]);
            d.links = more.here.items;
        }
    }

    const Record = struct { id: []const u8, start: u32, size: u32, flags: u8, mtime: u32, system: []const u8 = "" };

    fn encode(buf: *[256]u8, r: Record) []const u8 {
        const at = recordLen(r.id.len);
        const len = at + r.system.len + (at + r.system.len) % 2;
        const x = buf[0..len];
        @memset(x, 0);
        x[0] = @intCast(len);
        both(u32, x, 2, r.start);
        both(u32, x, 10, r.size);
        x[18..25].* = shortDate(r.mtime);
        x[25] = r.flags;
        both(u16, x, 28, 1);
        x[32] = @intCast(r.id.len);
        @memcpy(x[33..][0..r.id.len], r.id);
        @memcpy(x[at..][0..r.system.len], r.system);
        return x;
    }

    /// Calls `each` for all records of a directory.
    fn listing(b: *Builder, t: *const Tree, d: *const Dir, to: anytype) Error!void {
        const nodes = b.nodes.items;
        var buf: [256]u8 = undefined;
        const up = &t.dirs[d.up];
        try to.add(encode(&buf, .{ .id = "\x00", .start = d.start, .size = d.size, .flags = f.Flags.directory, .mtime = nodes[d.node].meta.mtime, .system = d.system }));
        try to.add(encode(&buf, .{ .id = "\x01", .start = up.start, .size = up.size, .flags = f.Flags.directory, .mtime = nodes[up.node].meta.mtime, .system = if (d.up == 0) b.above else up.system }));
        for (t.rows[d.first..][0..d.count]) |*r| {
            const n = &nodes[r.node];
            var x: Record = .{ .id = r.id, .start = 0, .size = 0, .flags = 0, .mtime = n.meta.mtime, .system = r.system };
            if (n.kind == .directory) {
                const c = &t.dirs[t.place[r.node]];
                x.start = c.start;
                x.size = c.size;
                x.flags = f.Flags.directory;
                try to.add(encode(&buf, x));
                continue;
            }
            var left = n.data.size;
            x.start = n.data.start;
            while (true) {
                x.size = @intCast(@min(left, max_part));
                left -= x.size;
                x.flags = if (left != 0) f.Flags.more else 0;
                try to.add(encode(&buf, x));
                if (left == 0) break;
                x.start += max_part / f.sector;
            }
        }
    }

    /// No record goes from one sector to the next.
    const Sizer = struct {
        len: u64 = 0,

        fn add(s: *Sizer, record: []const u8) Error!void {
            if (s.len % f.sector + record.len > f.sector) s.len = std.mem.alignForward(u64, s.len, f.sector);
            s.len += record.len;
        }
    };

    const Writer = struct {
        out: *Output,

        fn add(w: Writer, record: []const u8) Error!void {
            if (w.out.pos() % f.sector + record.len > f.sector) try w.out.pad(f.sector);
            try w.out.put(record);
        }
    };

    fn pathTable(out: *Output, t: *const Tree, endian: std.builtin.Endian) Error!void {
        for (t.dirs) |*d| {
            var x: [8]u8 = undefined;
            x[0] = @intCast(d.id.len);
            x[1] = 0;
            std.mem.writeInt(u32, x[2..6], d.start, endian);
            std.mem.writeInt(u16, x[6..8], @intCast(d.up + 1), endian);
            try out.put(&x);
            try out.put(d.id);
            if (d.id.len % 2 != 0) try out.put("\x00");
        }
        try out.pad(f.sector);
    }

    fn descriptor(b: *Builder, x: *[f.sector]u8, t: *const Tree, total: u32) void {
        const o = &b.options;
        x[0] = if (t.joliet) 2 else 1;
        // The names of the system, the volume, and everyone who had a part in it.
        for ([_][2]usize{ .{ 8, 72 }, .{ 190, 813 } }) |r| {
            @memset(x[r[0]..r[1]], ' ');
            if (t.joliet) {
                var i: usize = r[0];
                while (i + 1 < r[1]) : (i += 2) x[i] = 0;
            }
        }
        if (t.joliet) {
            x[88..91].* = "%/E".*;
            var i: usize = 40;
            var it: std.unicode.Utf8Iterator = .{ .bytes = if (std.unicode.utf8ValidateSlice(o.label)) o.label else "", .i = 0 };
            while (it.nextCodepoint()) |c| : (i += 2) {
                if (i == 72) break;
                std.mem.writeInt(u16, x[i..][0..2], if (c < 0x20 or c > 0xffff) '_' else @intCast(c), .big);
            }
        } else for (x[40..][0..o.label.len], o.label) |*to, c| {
            to.* = if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_';
        }
        both(u32, x, 80, total);
        both(u16, x, 120, 1);
        both(u16, x, 124, 1);
        both(u16, x, 128, f.sector);
        both(u32, x, 132, t.table_size);
        wr(u32, x, 140, t.table);
        std.mem.writeInt(u32, x[148..152], t.table + @as(u32, @intCast(sectors(t.table_size))), .big);
        var buf: [256]u8 = undefined;
        const d = &t.dirs[0];
        x[156..190].* = encode(&buf, .{ .id = "\x00", .start = d.start, .size = d.size, .flags = f.Flags.directory, .mtime = b.nodes.items[0].meta.mtime })[0..34].*;
        // Made, and changed; it never expires, and holds from the beginning.
        x[813..830].* = longDate(o.time);
        x[830..847].* = longDate(o.time);
        for ([_]usize{ 847, 864 }) |at| @memset(x[at..][0..16], '0');
        x[881] = 1;
    }

    fn catalog(b: *Builder, out: *Output) Error!void {
        var x: [f.sector]u8 = @splat(0);
        x[0] = 1;
        x[1] = @intFromEnum(b.boots.items[0].o.platform);
        x[30] = 0x55;
        x[31] = 0xaa;
        var sum: u16 = 0;
        for (0..16) |i| sum +%= rd(u16, &x, i * 2);
        wr(u16, &x, 28, 0 -% sum);
        var at: usize = 32;
        for (b.boots.items, 0..) |*boot, i| {
            if (i != 0) {
                x[at] = if (i + 1 == b.boots.items.len) 0x91 else 0x90;
                x[at + 1] = @intFromEnum(boot.o.platform);
                wr(u16, &x, at + 2, 1);
                at += 32;
            }
            const d = &b.nodes.items[@intFromEnum(boot.node)].data;
            x[at] = 0x88;
            // One that is too large for the number goes to the end of the volume: that is what 0 means.
            wr(u16, &x, at + 6, if (boot.o.platform == .x86) boot.o.sectors else std.math.cast(u16, (d.size + 511) / 512) orelse 0);
            wr(u32, &x, at + 8, d.start);
            at += 32;
        }
        try out.put(&x);
    }

    fn trees(b: *const Builder, all: *[2]Tree) []Tree {
        return all[0 .. 1 + @as(usize, @intFromBool(b.options.joliet))];
    }

    /// Where everything goes that is not the contents of files. Returns how many sectors it takes.
    fn plan(b: *Builder, all: *[2]Tree) Error!u64 {
        const nodes = b.nodes.items;
        std.mem.sort(Entry, b.entries.items, {}, struct {
            fn less(_: void, x: Entry, y: Entry) bool {
                return if (x.dir != y.dir) x.dir < y.dir else std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        for (b.entries.items, 0..) |e, i| {
            if (nodes[e.node].kind == .directory) nodes[e.dir].subdirs += 1;
            if (i == 0) continue;
            const last = b.entries.items[i - 1];
            if (last.dir == e.dir and std.mem.eql(u8, last.name, e.name)) return error.AlreadyExists;
        }
        const list = b.trees(all);
        for (list, 0..) |*t, i| t.* = try b.tree(i == 1);
        try b.rockRidge(&list[0]);

        var next: u64 = first_data;
        for (list) |*t| for (t.dirs) |*d| {
            var s: Sizer = .{};
            try b.listing(t, d, &s);
            const n = sectors(s.len);
            d.size = std.math.cast(u32, n * f.sector) orelse return error.TooBig;
            d.start = std.math.cast(u32, next) orelse return error.TooBig;
            next += n;
            for (d.links) |x| both(u32, x[4..12], 0, std.math.cast(u32, next + rd(u32, x, 4)) orelse return error.TooBig);
            next += sectors(d.areas.len);
        };
        for (list) |*t| {
            for (t.dirs) |*d| t.table_size += @intCast(8 + d.id.len + d.id.len % 2);
            t.table = std.math.cast(u32, next) orelse return error.TooBig;
            next += 2 * sectors(t.table_size);
        }
        return next - first_data;
    }

    /// Move the contents of all files up by `n` sectors.
    fn shift(b: *Builder, from: u64, end: u64, n: u32) Error!void {
        const buf = try b.gpa.alloc(u8, 1 << 20);
        defer b.gpa.free(buf);
        if (end + @as(u64, n) * f.sector > b.dev.size) return error.TooBig;
        // The last first: the old and the new place overlap.
        var at = end;
        while (at > from) {
            const part = buf[0..@intCast(@min(buf.len, at - from))];
            at -= part.len;
            try b.dev.read(at, part);
            try b.dev.write(at + @as(u64, n) * f.sector, part);
        }
        for (b.nodes.items) |*x| if (x.kind == .file and x.data.size != 0) {
            x.data.start = std.math.add(u32, x.data.start, n) catch return error.TooBig;
        };
    }

    /// Write all that is left. The image is complete once this returns its size. Nothing can be
    /// added afterwards, whether it succeeds or not.
    pub fn finish(b: *Builder) Error!u64 {
        std.debug.assert(!b.dry);
        var all: [2]Tree = undefined;
        var need = try b.plan(&all);
        const list = b.trees(&all);
        const boot_catalog = first_data + need;
        need += @intFromBool(b.boots.items.len != 0);
        // Whole blocks of the output.
        need = std.mem.alignForward(u64, need, Output.chunk / f.sector);

        try b.out.finish();
        const reserved = std.mem.alignForward(u64, b.options.reserve, Output.chunk);
        const from = first_data * f.sector + reserved;
        var end = std.mem.alignForward(u64, b.out.pos(), Output.chunk);
        if (need * f.sector > reserved) {
            const n = std.math.cast(u32, need - reserved / f.sector) orelse return error.TooBig;
            try b.shift(from, end, n);
            end += @as(u64, n) * f.sector;
        }
        const total = std.math.cast(u32, end / f.sector) orelse return error.TooBig;
        for (b.boots.items) |*x| if (x.o.info_table) {
            const d = &b.nodes.items[@intFromEnum(x.node)].data;
            const at = @as(u64, d.start) * f.sector;
            var first: [512]u8 = undefined;
            try b.dev.read(at, &first);
            @memset(first[8..64], 0);
            for ([_]u32{ f.first_descriptor, d.start, @intCast(d.size), x.sum }, 0..) |v, i| wr(u32, &first, 8 + i * 4, v);
            try b.dev.write(at, &first);
        };

        var out: Output = try .init(b.gpa, b.dev, first_data * f.sector);
        defer out.deinit(b.gpa);
        for (list) |*t| for (t.dirs) |*d| {
            std.debug.assert(out.pos() == @as(u64, d.start) * f.sector);
            const w: Writer = .{ .out = &out };
            try b.listing(t, d, w);
            try out.pad(f.sector);
            try out.put(d.areas);
            try out.pad(f.sector);
        };
        for (list) |*t| for ([_]std.builtin.Endian{ .little, .big }) |endian| try pathTable(&out, t, endian);
        if (b.boots.items.len != 0) try b.catalog(&out);
        // Of what was reserved too much, nothing may be left from before.
        while (out.pos() < first_data * f.sector + reserved) {
            try out.pad(Output.chunk);
            const zeros: [Output.chunk]u8 = @splat(0);
            if (out.pos() < first_data * f.sector + reserved) try out.put(&zeros);
        }

        var x: [(first_data - f.first_descriptor) * f.sector]u8 = @splat(0);
        var n: usize = 0;
        b.descriptor(x[0..f.sector], &list[0], total);
        if (b.boots.items.len != 0) {
            // It has to be the second one.
            n += 1;
            const d = x[n * f.sector ..][0..f.sector];
            @memcpy(d[7..][0..23], "EL TORITO SPECIFICATION");
            wr(u32, d, 71, std.math.cast(u32, boot_catalog) orelse return error.TooBig);
        }
        if (list.len == 2) {
            n += 1;
            b.descriptor(x[n * f.sector ..][0..f.sector], &list[1], total);
        }
        n += 1;
        x[n * f.sector] = 255;
        for (0..n + 1) |i| x[i * f.sector ..][1..7].* = "CD001\x01".*;
        const at = f.first_descriptor * f.sector;
        try b.dev.write(at + 512, x[512..]);
        try out.finish();
        try b.dev.write(at, x[0..512]);
        try b.dev.flush();
        return @as(u64, total) * f.sector;
    }
};
