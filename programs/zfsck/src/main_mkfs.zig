//! zmkfs: make an ext2/3/4 image, empty or filled from a directory.

const std = @import("std");
const zfsck = @import("zfsck");
const FileDevice = @import("file_device.zig").FileDevice;
const Tree = @import("dir_source.zig").Tree;
const guard = @import("guard.zig");

const usage =
    \\usage: zmkfs [options] IMAGE SIZE
    \\
    \\Make an ext2, ext3 or ext4 filesystem in a new image file. SIZE takes K, M, G or T.
    \\
    \\  -t ext2|ext3|ext4   (ext4)
    \\  -d DIR              fill it with the contents of DIR, with owners, modes, links, times
    \\                      and attributes
    \\  --spec FILE         then set owners and modes, or add devices, as FILE says; per line
    \\                      PATH -|d|p|c|b MODE UID GID [MAJOR MINOR]
    \\  --owner UID:GID     give everything from DIR this owner (the spec is applied after)
    \\  -b SIZE             block size: 1024, 2048 or 4096
    \\  -I SIZE             inode size (256)
    \\  -N COUNT            number of inodes
    \\  -i BYTES            bytes per inode (16384)
    \\  -J BLOCKS           journal size in blocks
    \\  -m PERCENT          blocks reserved for the superuser (5)
    \\  -L LABEL            volume label, up to 16 bytes
    \\  -O ^FEATURE,...     leave out has_journal, metadata_csum, 64bit or resize_inode
    \\  -U UUID             volume UUID
    \\  --time SECONDS      the time to record, and the newest time any file may have
    \\                      (default: $SOURCE_DATE_EPOCH, else now)
    \\  --seed TEXT         derive the UUID and the hash seed from TEXT, not from randomness
    \\  -F                  replace an existing image file
    \\  -q                  print nothing
    \\
    \\With --time and --seed the same input gives the same image, byte for byte.
    \\
;

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        std.debug.print("zmkfs: {s}\n", .{@errorName(e)});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var p: zfsck.mkfs.Params = .{ .uuid = undefined, .hash_seed = undefined, .time = 0 };
    var image: ?[]const u8 = null;
    var size: ?u64 = null;
    var source: ?[]const u8 = null;
    var spec: ?[]const u8 = null;
    var seed: ?[]const u8 = null;
    var uuid: ?[16]u8 = null;
    var time: ?u32 = null;
    var owner: ?[2]u32 = null;
    var force = false;
    var quiet = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        if (std.mem.eql(u8, a, "-F")) {
            force = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-q")) {
            quiet = true;
            continue;
        }
        if (a.len > 1 and a[0] == '-') {
            i += 1;
            if (i >= args.len) return misuse("an option lacks its value");
            const v = args[i];
            if (eq(a, "-t")) {
                p.version = std.meta.stringToEnum(zfsck.mkfs.Version, v) orelse return misuse("unknown type");
            } else if (eq(a, "-d")) source = v else if (eq(a, "--spec")) spec = v else if (eq(a, "--seed")) seed = v else if (eq(a, "-L")) p.label = v else if (eq(a, "-U")) {
                uuid = parseUuid(v) orelse return misuse("not a UUID");
            } else if (eq(a, "--owner")) {
                const colon = std.mem.indexOfScalar(u8, v, ':') orelse return misuse("--owner takes UID:GID");
                owner = .{ num(u32, v[0..colon]) orelse return misuse("bad UID"), num(u32, v[colon + 1 ..]) orelse return misuse("bad GID") };
            } else if (eq(a, "-O")) {
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |x| {
                    if (eq(x, "^has_journal")) p.journal = false else if (eq(x, "^metadata_csum")) p.metadata_csum = false else if (eq(x, "^64bit")) p.@"64bit" = false else if (eq(x, "^resize_inode")) p.resize_inode = false else return misuse("-O can only leave out has_journal, metadata_csum, 64bit or resize_inode");
                }
            } else {
                const n = num(u32, v) orelse return misuse("not a number");
                if (eq(a, "-b")) p.block_size = n else if (eq(a, "-N")) p.inodes = n else if (eq(a, "-i")) p.bytes_per_inode = n else if (eq(a, "-J")) p.journal_blocks = n else if (eq(a, "--time")) time = n else if (eq(a, "-I")) {
                    p.inode_size = std.math.cast(u16, n) orelse return misuse("bad inode size");
                } else if (eq(a, "-m")) {
                    p.reserved_percent = std.math.cast(u8, n) orelse return misuse("bad percentage");
                } else return misuse("unknown option");
            }
        } else if (image == null) image = a else if (size == null) size = parseSize(a) orelse return misuse("bad size") else return misuse("too many arguments");
    }
    const path = image orelse return misuse("no image named");
    const bytes = size orelse return misuse("no size given");

    if (time == null) if (init.environ_map.get("SOURCE_DATE_EPOCH")) |v| {
        time = num(u32, v) orelse return misuse("SOURCE_DATE_EPOCH is not a number of seconds");
    };
    p.time = time orelse std.math.cast(u32, std.Io.Clock.real.now(io).toSeconds()) orelse 0;
    if (seed) |s| {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(s, &h, .{});
        p.uuid = h[0..16].*;
        p.hash_seed = h[16..32].*;
    } else {
        try io.randomSecure(&p.uuid);
        try io.randomSecure(&p.hash_seed);
    }
    // Version 4, variant 1, whichever way the bytes came about.
    p.uuid[6] = p.uuid[6] & 0x0f | 0x40;
    p.uuid[8] = p.uuid[8] & 0x3f | 0x80;
    if (uuid) |u| p.uuid = u;

    var tree: Tree = .{ .arena = arena, .io = io };
    defer tree.deinit();
    tree.root.mtime = .{ .sec = p.time };
    if (source) |dir| tree.load(dir) catch |e| {
        std.debug.print("zmkfs: {s}\n", .{if (tree.problem.len != 0) tree.problem else @errorName(e)});
        return 1;
    };
    if (owner) |o| Tree.chown(&tree.root, o[0], o[1]);
    if (spec) |s| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, s, arena, .limited(16 << 20));
        tree.spec(text) catch {
            std.debug.print("zmkfs: {s}: bad line: {s}\n", .{ s, tree.problem });
            return 1;
        };
    }
    Tree.clampTimes(&tree.root, p.time);

    // Only ever a file of our own: created new, or with -F an existing regular file.
    if (force) if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| {
        if (st.kind != .file) {
            std.debug.print("zmkfs: {s} is not a regular file\n", .{path});
            return 1;
        }
        if (try guard.refusal(arena, io, path)) |why| {
            std.debug.print("zmkfs: {s}: {s}\n", .{ path, why });
            return 1;
        }
    } else |_| {};
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .exclusive = !force }) catch |e| {
        std.debug.print("zmkfs: {s}: {s}\n", .{ path, if (e == error.PathAlreadyExists) "already exists (-F replaces it)" else @errorName(e) });
        return 1;
    };
    defer file.close(io);
    try file.setLength(io, bytes);
    p.zeroed = true;
    var fd: FileDevice = .{ .io = io, .file = file, .size = bytes, .writable = true };
    const r = zfsck.mkfs.make(init.gpa, fd.device(), p, &tree.root) catch |e| {
        // Half a filesystem is worse than none.
        file.setLength(io, 0) catch {};
        std.debug.print("zmkfs: {s}{s}{s}\n", .{ explain(e), if (tree.problem.len != 0) ": " else "", tree.problem });
        return 1;
    };
    if (!r.journal and p.version != .ext2 and p.journal)
        std.debug.print("zmkfs: {s} is too small for a journal; it has none\n", .{path});
    if (!quiet) std.debug.print("{s}: {t}, {d} blocks of {d} bytes ({d} free), {d} inodes ({d} free), UUID {s}\n", .{
        path, p.version, r.blocks, r.block_size, r.free_blocks, r.inodes, r.free_inodes, formatUuid(p.uuid),
    });
    return 0;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn num(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn parseSize(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const shift: u6 = switch (s[s.len - 1]) {
        'K', 'k' => 10,
        'M', 'm' => 20,
        'G', 'g' => 30,
        'T', 't' => 40,
        else => 0,
    };
    const n = num(u64, if (shift == 0) s else s[0 .. s.len - 1]) orelse return null;
    return std.math.mul(u64, n, @as(u64, 1) << shift) catch null;
}

fn parseUuid(s: []const u8) ?[16]u8 {
    var out: [16]u8 = undefined;
    if (s.len != 36) return null;
    var k: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (s[i] != '-') return null;
            i += 1;
            continue;
        }
        out[k] = std.fmt.parseInt(u8, s[i..][0..2], 16) catch return null;
        k += 1;
        i += 2;
    }
    return out;
}

fn formatUuid(u: [16]u8) [36]u8 {
    var out: [36]u8 = @splat('-');
    var at: usize = 0;
    for (u, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) at += 1;
        out[at] = "0123456789abcdef"[b >> 4];
        out[at + 1] = "0123456789abcdef"[b & 15];
        at += 2;
    }
    return out;
}

fn misuse(why: []const u8) u8 {
    std.debug.print("zmkfs: {s}\n{s}", .{ why, usage });
    return 2;
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.TooSmall => "the image is too small",
        error.NoSpace => "the files do not fit in the image",
        error.NoInodes => "the tree needs more inodes than -N allows",
        error.BadParameter => "the options contradict each other or are out of range",
        error.BadNode => "a file's name, type or link cannot be stored",
        error.AttrsTooLarge => "a file's attributes do not fit in one block",
        error.InputOutput => "read or write error",
        else => @errorName(e),
    };
}
