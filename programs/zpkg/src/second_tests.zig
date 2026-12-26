//! An auditor's second opinion on what zpkg may delete. A disk of blocks: a deleted file's blocks go to the
//! next one at once, and after a power cut each block, inode and name is as it was before or after its last
//! change. So a file can come back whose blocks another one has by now; then the kernel does not vouch for
//! the disk. `mayGo` is the rule of DECISIONS.md section 6 once more, from the raw files, with nothing of client.zig.
//!
//! `zig test src/second_tests.zig` takes some lives. Built as a program: FIRST SECONDS goes on from that seed, FIRST 0
//! tells one life step by step, and a third argument lets people run gc without e2fsck,
//! or, if it is "conf", follows one configuration file.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const vfs = zpkg.vfs;
const Error = vfs.Error;
const Allocator = std.mem.Allocator;
const Client = zpkg.client.Client;
const Sha256 = std.crypto.hash.sha2.Sha256;

const bs = 512;
const Names = std.array_hash_map.String(u32);
const Extent = struct { size: usize = 0, blocks: []const u32 = &.{} };
const Inode = struct {
    kind: vfs.Kind,
    mode: u16 = 0o755,
    target: []const u8 = "",
    now: Extent = .{},
    safe: Extent = .{},
    names: Names = .empty,
    safe_names: Names = .empty,
};

const Disk = struct {
    a: Allocator,
    r: std.Random,
    inodes: std.ArrayList(Inode) = .empty,
    data: [][bs]u8,
    safe: [][bs]u8,
    used: []bool,
    /// Blocks that names take.
    names: usize = 0,
    size: usize,
    /// Changes and flushes until the power fails or one fails.
    left: usize = std.math.maxInt(usize),
    kills: bool = true,
    count: usize = 0,
    off: bool = false,
    hit: bool = false,
    ran_out: bool = false,
    word: bool = true,
    /// During `freeLeftovers`: how many yeses are not used up yet. Each deletion takes the last one.
    yeses: ?usize = null,
    /// Answers "yes" that the kernel still gives.
    yes: usize = std.math.maxInt(usize),
    /// The folder is flushed after each name taken out of it, as a change of its own.
    flush_each: bool = false,
    /// A block that is given out reads as zeros until it is written, on the disk too.
    zeroed: bool = false,

    const total = 6000;

    fn init(a: Allocator, r: std.Random, size: usize) !Disk {
        var d: Disk = .{ .a = a, .r = r, .size = size, .data = try a.alloc([bs]u8, total), .safe = try a.alloc([bs]u8, total), .used = try a.alloc(bool, total) };
        for (d.data, d.safe) |*x, *y| {
            r.bytes(x);
            y.* = x.*;
        }
        @memset(d.used, false);
        try d.inodes.append(a, .{ .kind = .dir });
        return d;
    }
    fn copy(d: Disk, a: Allocator) !Disk {
        var out = d;
        out.a = a;
        out.data = try a.dupe([bs]u8, d.data);
        out.safe = try a.dupe([bs]u8, d.safe);
        out.used = try a.dupe(bool, d.used);
        out.inodes = .empty;
        for (d.inodes.items) |n| {
            var m = n;
            m.names = try n.names.clone(a);
            m.safe_names = try n.safe_names.clone(a);
            try out.inodes.append(a, m);
        }
        return out;
    }

    /// The power comes back.
    fn restart(d: *Disk) !void {
        return d.restartWith(d.r.uintLessThan(u8, 5));
    }
    /// 0: all is there, 1: only what was flushed.
    fn restartWith(d: *Disk, lean: u8) !void {
        for (d.data, d.safe) |*x, *y| {
            if (!d.kept(lean)) x.* = y.*;
            y.* = x.*;
        }
        for (d.inodes.items) |*n| {
            if (!d.kept(lean)) n.now = n.safe;
            n.safe = n.now;
            var names: Names = .empty;
            for ([_]Names{ n.safe_names, n.names }) |which| for (which.keys()) |k| {
                if (names.contains(k)) continue;
                const x = n.names.get(k);
                const y = n.safe_names.get(k);
                if (if (x == y or d.kept(lean)) x else y) |i| try names.put(d.a, k, i);
            };
            n.names = names;
            n.safe_names = try names.clone(d.a);
        }
        if (d.inodes.items[0].names.get("run")) |i| {
            d.inodes.items[i].names = .empty;
            d.inodes.items[i].safe_names = .empty;
        }
        d.calm();
        d.word = try d.mount() == 0;
    }
    fn kept(d: *Disk, lean: u8) bool {
        return if (lean == 0) true else if (lean == 1) false else d.r.boolean();
    }
    fn calm(d: *Disk) void {
        d.left = std.math.maxInt(usize);
        d.yes = std.math.maxInt(usize);
        d.off = false;
        d.hit = false;
        d.ran_out = false;
        d.count = 0;
    }
    /// Which blocks are taken, from the names down; returns how many more than one file has.
    fn mount(d: *Disk) !usize {
        @memset(d.used, false);
        return d.walk(try d.a.dupe(bool, d.used), false);
    }
    /// e2fsck: each file gets blocks of its own.
    fn repair(d: *Disk) !void {
        @memcpy(d.safe, d.data);
        for (d.inodes.items) |*n| n.safe_names = try n.names.clone(d.a);
        _ = try d.mount();
        const seen = try d.a.alloc(bool, total);
        @memset(seen, false);
        _ = try d.walk(seen, true);
        if (try d.mount() != 0) return error.Fsck;
        d.word = true;
    }
    fn walk(d: *Disk, seen: []bool, clone: bool) !usize {
        d.names = 0;
        var shared: usize = 0;
        var queue: std.ArrayList(u32) = .empty;
        try queue.append(d.a, 0);
        var at: usize = 0;
        while (at < queue.items.len) : (at += 1) {
            const n = &d.inodes.items[queue.items[at]];
            d.names += (n.names.count() + 7) / 8;
            const own = try d.a.dupe(u32, n.now.blocks);
            for (own) |*b| {
                if (seen[b.*]) {
                    shared += 1;
                    if (clone) {
                        const fresh = std.mem.indexOfScalar(bool, d.used, false).?;
                        d.data[fresh] = d.data[b.*];
                        d.safe[fresh] = d.data[b.*];
                        b.* = @intCast(fresh);
                    }
                }
                seen[b.*] = true;
                d.used[b.*] = true;
            }
            n.now.blocks = own;
            // Nothing is under way when a disk is mounted or repaired.
            n.safe = n.now;
            try queue.appendSlice(d.a, n.names.values());
        }
        return shared;
    }

    fn step(d: *Disk) Error!void {
        if (d.off) return error.IoFailed;
        d.count += 1;
        if (d.left > 0) {
            d.left -= 1;
            return;
        }
        d.left = std.math.maxInt(usize);
        d.hit = true;
        d.off = d.kills;
        return error.IoFailed;
    }
    fn taken(d: *Disk) usize {
        return d.names + std.mem.count(bool, d.used, &.{true});
    }
    fn full(d: *Disk) Error {
        d.ran_out = true;
        return error.NoSpaceLeft;
    }
    fn look(d: *Disk, path: []const u8) ?u32 {
        var at: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            if (d.inodes.items[at].kind != .dir) return null;
            at = d.inodes.items[at].names.get(part) orelse return null;
        }
        return at;
    }
    fn of(ctx: *anyopaque) *Disk {
        return @ptrCast(@alignCast(ctx));
    }
    fn make(ctx: *anyopaque, path: []const u8, inode: Inode) Error!u32 {
        const d = of(ctx);
        const p = d.look(vfs.parentOf(path)) orelse return error.FileNotFound;
        const name = std.fs.path.basenamePosix(path);
        if (d.inodes.items[p].names.contains(name)) return error.PathAlreadyExists;
        const grows = d.inodes.items[p].names.count() % 8 == 0;
        try d.step();
        if (grows and d.taken() >= d.size) return d.full();
        d.names += @intFromBool(grows);
        const i: u32 = @intCast(d.inodes.items.len);
        try d.inodes.append(d.a, inode);
        try d.inodes.items[p].names.put(d.a, try d.a.dupe(u8, name), i);
        return i;
    }
    fn mkdir(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .dir });
    }
    fn mkdirOwn(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .dir, .mode = 0o700 });
    }
    fn createNew(ctx: *anyopaque, path: []const u8, mode: u16) Error!vfs.Handle {
        return try make(ctx, path, .{ .kind = .file, .mode = mode });
    }
    fn symlink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .link, .target = try of(ctx).a.dupe(u8, target) });
    }
    fn open(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const i = d.look(path) orelse return error.FileNotFound;
        return if (d.inodes.items[i].kind == .file) i else error.FileNotFound;
    }
    fn read(ctx: *anyopaque, h: vfs.Handle, offset: u64, buf: []u8) Error!usize {
        const d = of(ctx);
        const e = d.inodes.items[@intCast(h)].now;
        if (offset >= e.size) return 0;
        const at: usize = @intCast(offset);
        const from = d.data[e.blocks[at / bs]][at % bs ..];
        const n = @min(buf.len, from.len, e.size - at);
        @memcpy(buf[0..n], from[0..n]);
        return n;
    }
    fn write(ctx: *anyopaque, h: vfs.Handle, offset: u64, bytes: []const u8) Error!void {
        const d = of(ctx);
        try d.step();
        const n = &d.inodes.items[@intCast(h)];
        const end = @as(usize, @intCast(offset)) + bytes.len;
        const want = (@max(end, n.now.size) + bs - 1) / bs;
        const blocks = try d.a.alloc(u32, want);
        @memcpy(blocks[0..n.now.blocks.len], n.now.blocks);
        var fits = true;
        for (blocks[n.now.blocks.len..], n.now.blocks.len..) |*b, k| {
            if (d.taken() >= d.size) {
                fits = false;
                n.now = .{ .size = @max(n.now.size, k * bs), .blocks = blocks[0..k] };
                break;
            }
            b.* = @intCast(std.mem.indexOfScalar(bool, d.used, false).?);
            d.used[b.*] = true;
            // Behind the end of the file, too.
            if (d.zeroed) {
                d.data[b.*] = @splat(0);
                d.safe[b.*] = @splat(0);
            }
        } else n.now = .{ .size = @max(n.now.size, end), .blocks = blocks };
        for (bytes, @intCast(offset)..) |x, at| {
            if (at >= n.now.size) break;
            d.data[n.now.blocks[at / bs]][at % bs] = x;
        }
        if (!fits) return d.full();
    }
    fn setLen(ctx: *anyopaque, h: vfs.Handle, len: u64) Error!void {
        const d = of(ctx);
        try d.step();
        const n = &d.inodes.items[@intCast(h)];
        if (len >= n.now.size) return;
        const keep: usize = @intCast((len + bs - 1) / bs);
        for (n.now.blocks[keep..]) |b| d.used[b] = false;
        n.now = .{ .size = @intCast(len), .blocks = n.now.blocks[0..keep] };
        // Whoever makes the file longer again finds zeros there.
        if (len % bs != 0) @memset(d.data[n.now.blocks[keep - 1]][@intCast(len % bs)..], 0);
    }
    fn sync(ctx: *anyopaque, h: vfs.Handle) Error!void {
        const d = of(ctx);
        try d.step();
        const n = &d.inodes.items[@intCast(h)];
        for (n.now.blocks) |b| d.safe[b] = d.data[b];
        n.safe = n.now;
    }
    fn close(_: *anyopaque, _: vfs.Handle) void {}
    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const d = of(ctx);
        const i = d.look(path) orelse return if (d.off) error.IoFailed else error.FileNotFound;
        try d.step();
        d.inodes.items[i].safe_names = try d.inodes.items[i].names.clone(d.a);
    }
    /// Names only, wherever they are.
    fn syncAll(ctx: *anyopaque, _: []const []const u8) Error!void {
        const d = of(ctx);
        try d.step();
        for (d.inodes.items) |*n| n.safe_names = try n.names.clone(d.a);
    }
    fn readLink(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]const u8 {
        const d = of(ctx);
        const i = d.look(path) orelse return error.FileNotFound;
        return if (d.inodes.items[i].kind == .link) a.dupe(u8, d.inodes.items[i].target) else error.FileNotFound;
    }
    fn replaceLink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        unlink(ctx, path) catch |e| if (e != error.FileNotFound) return e;
        return symlink(ctx, target, path);
    }
    fn lstat(ctx: *anyopaque, path: []const u8) Error!?vfs.Stat {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const n = d.inodes.items[d.look(path) orelse return null];
        return .{ .kind = n.kind, .size = n.now.size, .mode = n.mode };
    }
    fn list(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]vfs.Entry {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const n = d.inodes.items[d.look(path) orelse return error.FileNotFound];
        if (n.kind != .dir) return error.NotDir;
        const out = try a.alloc(vfs.Entry, n.names.count());
        for (n.names.keys(), n.names.values(), out) |k, i, *e| e.* = .{ .name = k, .kind = d.inodes.items[i].kind };
        return out;
    }
    fn take(ctx: *anyopaque, path: []const u8, dir: bool) Error!void {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const p = d.look(vfs.parentOf(path)) orelse return error.FileNotFound;
        const name = std.fs.path.basenamePosix(path);
        const i = d.inodes.items[p].names.get(name) orelse return error.FileNotFound;
        const n = d.inodes.items[i];
        if (dir != (n.kind == .dir)) return if (dir) error.NotDir else error.IsDir;
        if (dir and n.names.count() != 0) return error.DirNotEmpty;
        if (d.yeses) |y| {
            if (y == 0) std.debug.panic("{s} goes without the kernel's word", .{path});
            d.yeses = 0;
        }
        try d.step();
        _ = d.inodes.items[p].names.orderedRemove(name);
        if (d.inodes.items[p].names.count() % 8 == 0) d.names -|= 1;
        for (n.now.blocks) |b| d.used[b] = false;
        if (d.flush_each) try syncDir(ctx, vfs.parentOf(path));
    }
    fn unlink(ctx: *anyopaque, path: []const u8) Error!void {
        return take(ctx, path, false);
    }
    fn rmdir(ctx: *anyopaque, path: []const u8) Error!void {
        return take(ctx, path, true);
    }
    fn fs(d: *Disk) vfs.Fs {
        return .{ .ctx = d, .vtable = &.{ .mkdir = mkdir, .createNew = createNew, .openWrite = open, .openRead = open, .read = read, .write = write, .setLen = setLen, .sync = sync, .close = close, .symlink = symlink, .readLink = readLink, .replaceLink = replaceLink, .lstat = lstat, .list = list, .unlink = unlink, .rmdir = rmdir, .syncDir = syncDir, .syncAll = syncAll, .mkdirOwn = mkdirOwn } };
    }
    fn maps(ctx: *anyopaque, _: []const u8) bool {
        const d = of(ctx);
        if (d.yeses != null) d.yeses = 0;
        if (!d.word or d.yes == 0) return false;
        if (d.yeses != null) d.yeses = 1;
        d.yes -= 1;
        return true;
    }

    // ---- looking at it from outside ----

    fn text(d: *Disk, path: []const u8) !?[]const u8 {
        const i = d.look(path) orelse return null;
        const n = d.inodes.items[i];
        if (n.kind != .file) return null;
        const out = try d.a.alloc(u8, n.now.size);
        for (out, 0..) |*x, at| x.* = d.data[n.now.blocks[at / bs]][at % bs];
        return out;
    }
    fn entries(d: *Disk, path: []const u8) Names {
        const i = d.look(path) orelse return .empty;
        return d.inodes.items[i].names;
    }
    /// All that is below an inode, now or as last flushed.
    fn digest(d: *Disk, i: u32, safe: bool, h: *Sha256) void {
        const n = d.inodes.items[i];
        h.update(@tagName(n.kind));
        h.update(n.target);
        const e = if (safe) n.safe else n.now;
        for (e.blocks, 0..) |b, k| h.update((if (safe) d.safe else d.data)[b][0..@min(bs, e.size - k * bs)]);
        const names = if (safe) n.safe_names else n.names;
        var sum: [32]u8 = @splat(0);
        for (names.keys(), names.values()) |name, child| {
            var g: Sha256 = .init(.{});
            g.update(name);
            d.digest(child, safe, &g);
            for (&sum, g.finalResult()) |*x, y| x.* ^= y;
        }
        h.update(&sum);
    }
    fn sumOf(d: *Disk, i: u32, safe: bool) [32]u8 {
        var h: Sha256 = .init(.{});
        d.digest(i, safe, &h);
        return h.finalResult();
    }
    /// Done by someone else, and flushed.
    fn plant(d: *Disk, path: []const u8, inode: Inode, content: []const u8) !void {
        const p = d.look(vfs.parentOf(path)).?;
        const name = try d.a.dupe(u8, std.fs.path.basenamePosix(path));
        if (d.inodes.items[p].names.contains(name)) return;
        const i: u32 = @intCast(d.inodes.items.len);
        try d.inodes.append(d.a, inode);
        try d.inodes.items[p].names.put(d.a, name, i);
        try d.inodes.items[p].safe_names.put(d.a, name, i);
        if (inode.kind == .file) {
            const old = d.size;
            d.size = total;
            defer d.size = old;
            try write(d, i, 0, content);
            try sync(d, i);
        }
        d.names += 1;
    }
};

// ---- what may go, a second time ----

fn number(name: []const u8) ?u64 {
    const n = std.fmt.parseInt(u64, name, 10) catch return null;
    var buf: [20]u8 = undefined;
    // Only as it would be printed.
    return if (n != 0 and std.mem.eql(u8, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable, name)) n else null;
}

const Record = struct { seq: u64, trial: bool, target: u64, good: u64, booted: u64, failed: u64, config: u64, plan: u64, sums: [2][32]u8, highest: u64 = 0, unsure: bool = false };

/// By the offsets, not by state.zig.
fn record(bytes: []const u8) ?Record {
    if (bytes.len != 4096 or !std.mem.eql(u8, bytes[0..8], "ZPKGSLOT")) return null;
    const u = struct {
        fn at(b: []const u8, o: usize) u64 {
            return std.mem.readInt(u64, b[o..][0..8], .little);
        }
    }.at;
    const len = u(bytes, 16);
    if (len > 4096 - 56) return null;
    var h: Sha256 = .init(.{});
    h.update(bytes[0..24]);
    h.update(bytes[56..][0..@intCast(len)]);
    if (!std.mem.eql(u8, &h.finalResult(), bytes[24..56])) return null;
    const p = bytes[56..];
    return .{ .seq = u(bytes, 8), .trial = p[1] == 1, .target = u(p, 8), .good = u(p, 250), .booted = u(p, 492), .failed = u(p, 500), .config = u(p, 508), .plan = u(p, 516), .sums = .{ p[16..48].*, p[258..290].* }, .highest = std.mem.readInt(u40, p[3..8], .little) & ((1 << 39) - 1), .unsure = p[7] >= 128 };
}
fn newest(d: *Disk) !Record {
    const x = if (try d.text("zpkg/state.0")) |t| record(t) else null;
    const y = if (try d.text("zpkg/state.1")) |t| record(t) else null;
    var s = if (x == null) y orelse return error.NoState else if (y != null and y.?.seq > x.?.seq) y.? else x.?;
    if (x == null or y == null) s.unsure = true;
    return s;
}

/// The stores of a generation; null when zpkg could not have written it so.
fn storesOf(d: *Disk, n: u64) !?[]const []const u8 {
    const bytes = try d.text(try std.fmt.allocPrint(d.a, "zpkg/gen/{d}/db.json", .{n})) orelse return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, d.a, bytes, .{}) catch return null;
    if (v != .object) return null;
    const o = v.object;
    if ((o.get("format") orelse return null).integer != 1 or (o.get("number") orelse return null).integer != n) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for ((o.get("packages") orelse return null).array.items) |p| try out.append(d.a, p.object.get("store").?.string);
    return out.items;
}

fn mayGo(d: *Disk) !Names {
    const none: Names = .empty;
    var go: Names = .empty;
    const s = try newest(d);
    if (s.trial) return none;
    var top: u64 = @max(s.failed, s.highest);
    const runs = d.look("run/zpkg/current");
    const link = if (runs) |i| d.inodes.items[i].target else "";
    for ([_]u64{ s.target, s.good }, s.sums) |n, sum| if (n != 0) {
        const bytes = try d.text(try std.fmt.allocPrint(d.a, "zpkg/gen/{d}/db.json", .{n})) orelse return none;
        var got: [32]u8 = undefined;
        Sha256.hash(bytes, &got, .{});
        if (!std.mem.eql(u8, &got, &sum)) return none;
    };
    for ([_]u64{ s.target, s.good, s.booted, s.config }) |n| {
        top = @max(top, n);
        if (n != 0 and try storesOf(d, n) == null) return none;
    }
    var broken: std.ArrayList(u64) = .empty;
    var used: Names = .empty;
    const gens = d.entries("zpkg/gen");
    for (gens.keys(), gens.values()) |name, i| {
        const n = number(name) orelse return none;
        if (d.inodes.items[i].kind != .dir) return none;
        if (d.inodes.items[i].names.count() == 0) {
            try go.put(d.a, try std.fmt.allocPrint(d.a, "zpkg/gen/{d}", .{n}), 0);
            continue;
        }
        const db = d.inodes.items[i].names.get("db.json");
        if (db == null) {
            try broken.append(d.a, n);
            continue;
        }
        const bytes = try d.text(try std.fmt.allocPrint(d.a, "zpkg/gen/{d}/db.json", .{n})) orelse return none;
        if (std.json.parseFromSliceLeaky(std.json.Value, d.a, bytes, .{})) |_| {} else |_| {
            try broken.append(d.a, n);
            continue;
        }
        const stores = try storesOf(d, n) orelse return none;
        if (s.highest != 0 and !s.unsure and n > s.highest and !std.mem.startsWith(u8, link, try std.fmt.allocPrint(d.a, "/zpkg/gen/{d}/", .{n}))) {
            try go.put(d.a, try std.fmt.allocPrint(d.a, "zpkg/gen/{d}", .{n}), 0);
            continue;
        }
        for (stores) |p| {
            const at = d.entries("zpkg/store").get(p) orelse return none;
            if (d.inodes.items[at].kind != .dir) return none;
            try used.put(d.a, p, 0);
        }
        top = @max(top, n);
    }
    for (broken.items) |n| if (n <= top) return none;
    for (broken.items) |n| try go.put(d.a, try std.fmt.allocPrint(d.a, "zpkg/gen/{d}", .{n}), 0);
    const dl = d.entries("zpkg/dl");
    for (dl.keys(), dl.values()) |name, i| {
        if (!std.mem.endsWith(u8, name, ".zpk") or d.inodes.items[i].kind != .file) continue;
        if (number(name[0 .. name.len - 4]) != null) try go.put(d.a, try std.fmt.allocPrint(d.a, "zpkg/dl/{s}", .{name}), 0);
    }
    const store = d.entries("zpkg/store");
    for (store.keys(), store.values()) |name, i| {
        const dash = std.mem.indexOfScalar(u8, name, '-') orelse continue;
        if (d.inodes.items[i].kind != .dir or used.contains(name) or number(name[0..dash]) == null) continue;
        try go.put(d.a, try std.fmt.allocPrint(d.a, "zpkg/store/{s}", .{name}), 0);
    }
    return go;
}

// ---- lives ----

const p6 = &@as([6000]u8, @splat('p'));
const catalogue = [_]world.Spec{
    world.lib1,                                                                                                                                                                                                          world.hello1, world.base1, world.lib2,
    world.spec("big", "1.0.0", &.{}, &.{ .{ .path = "bin/big", .content = p6 }, .{ .path = "etc/big.conf", .content = p6[0..2500] }, .{ .path = "share/a/b", .content = "b" }, .{ .path = "share/a/c", .link = "b" } }), world.hello2, world.base2, world.spec("big", "1.1.0", &.{}, &.{ .{ .path = "bin/big", .content = p6[0..3000] }, .{ .path = "etc/big.conf", .content = p6[0..700] } }),
    world.system("base", "3.0.0", &.{ .{ .path = "boot/kernel", .content = "kernel 3" }, .{ .path = "etc/motd", .content = p6[0..1800] } }),
};

/// Lets a person do what the message about a full disk says, without e2fsck.
var obey = false;
/// One life, told step by step.
var trace = false;
var counts: struct { free: usize = 0, exact: usize = 0, gone: usize = 0, cuts: usize = 0, unsound: usize = 0, full: usize = 0, back: usize = 0, odd: usize = 0, due: usize = 0, configs: usize = 0, taken_for_edits: usize = 0 } = .{};

const Life = struct {
    a: Allocator,
    d: *Disk,
    repo: world.Repo,
    loader: bool,

    fn client(l: *Life) Client {
        return .{ .arena = l.a, .fs = l.d.fs(), .now = world.now, .config = .{ .arch = "x86_64", .has_loader = l.loader }, .sound = .{ .ctx = l.d, .maps = Disk.maps } };
    }

    /// Everything at the top of zpkg's folders, and a stranger's file: what it is made of, where that is safe.
    fn seen(l: *Life) !std.array_hash_map.String([32]u8) {
        var out: std.array_hash_map.String([32]u8) = .empty;
        // Where two files share a block, writing one in place changes the other. `sane` still judges.
        if (!l.d.word) return out;
        for ([_][]const u8{ "zpkg/dl", "zpkg/gen", "zpkg/store", "home" }) |folder| {
            const at = l.d.look(folder) orelse continue;
            const n = l.d.inodes.items[at];
            for (n.names.keys(), n.names.values()) |name, i| {
                const sum = l.d.sumOf(i, false);
                if (n.safe_names.get(name) != i or !std.mem.eql(u8, &sum, &l.d.sumOf(i, true))) continue;
                try out.put(l.a, try std.fmt.allocPrint(l.a, "{s}/{s}", .{ folder, name }), sum);
            }
        }
        return out;
    }
    fn things(l: *Life) !Names {
        var out: Names = .empty;
        for ([_][]const u8{ "zpkg/dl", "zpkg/gen", "zpkg/store" }) |f| for (l.d.entries(f).keys()) |k| try out.put(l.a, try std.fmt.allocPrint(l.a, "{s}/{s}", .{ f, k }), 0);
        return out;
    }
    fn intact(l: *Life, was: std.array_hash_map.String([32]u8), go: Names) !void {
        for (was.keys(), was.values()) |path, sum| {
            if (go.contains(path)) continue;
            const i = l.d.look(path) orelse {
                std.debug.print("{s} has gone\n", .{path});
                return error.WrongDeletion;
            };
            if (!std.mem.eql(u8, &sum, &l.d.sumOf(i, false))) {
                std.debug.print("{s} has changed\n", .{path});
                return error.WrongDeletion;
            }
        }
    }

    fn start(l: *Life) !void {
        while (true) {
            try l.d.restart();
            if (trace) {
                for ([_][]const u8{ "0", "1" }) |i| {
                    const t = try l.d.text(try std.fmt.allocPrint(l.a, "zpkg/state.{s}", .{i})) orelse "";
                    std.debug.print("  start: state.{s} {d} bytes {?any}\n", .{ i, t.len, if (record(t)) |x| .{ x.seq, x.trial, x.target, x.good } else null });
                }
            }
            counts.cuts += 1;
            if (!l.d.word) {
                counts.unsound += 1;
                if (l.d.r.boolean() and !obey) try l.d.repair();
            }
            l.d.kills = true;
            if (l.d.r.uintLessThan(u8, 4) == 0) l.d.left = l.d.r.uintLessThan(usize, 25);
            var c = l.client();
            if (l.loader) l.load(&c) catch |e| if (l.d.off) continue else return e;
            _ = c.activate() catch |e| if (l.d.off) continue else if (e != error.NoSpaceLeft) return e;
            if (l.d.off) continue;
            l.d.calm();
            return;
        }
    }
    fn load(l: *Life, c: *Client) !void {
        const state = zpkg.state;
        const p: zpkg.slots.Pair = .{ .fs = c.fs, .path = state.path, .max = state.State.encoded_len, .fixed = state.file_size };
        const b = state.State.decode((try p.read(l.a)).?.payload).?.boot();
        if (b.start.kernel.path.len != 0) {
            const image = try c.fs.readFile(l.a, b.start.kernel.path, 1 << 20) orelse return error.NoKernel;
            if (!std.mem.eql(u8, &zpkg.json.hexDigest(image), &std.fmt.bytesToHex(b.start.kernel.sha256, .lower))) return error.WrongKernel;
        }
        try p.write(l.a, &b.next.encode());
    }

    fn tell(l: *Life, n: usize) !void {
        const s = try newest(l.d);
        std.debug.print("{d}: sound {} trial {} target {d} good {d} booted {d} failed {d} config {d} plan {d};", .{ n, l.d.word, s.trial, s.target, s.good, s.booted, s.failed, s.config, s.plan });
        for ([_][]const u8{ "zpkg/gen", "zpkg/store", "zpkg/dl" }) |f| for (l.d.entries(f).keys()) |k| std.debug.print(" {s}", .{k});
        for ([_]u64{ s.target, s.good, s.booted, s.config }) |g| {
            const i = l.d.look(try std.fmt.allocPrint(l.a, "zpkg/gen/{d}/db.json", .{g})) orelse continue;
            std.debug.print(" [{d}: {any}]", .{ g, l.d.inodes.items[i].now.blocks });
        }
        std.debug.print("\n", .{});
    }

    fn sameConfig(l: *Life, store: []const u8, path: []const u8) !void {
        for (l.d.entries(try std.fmt.allocPrint(l.a, "{s}{s}", .{ store, path })).keys()) |k| {
            const at = try std.fmt.allocPrint(l.a, "{s}/{s}", .{ path, k });
            const want = try l.d.text(try std.fmt.allocPrint(l.a, "{s}{s}", .{ store, at })) orelse {
                try l.sameConfig(store, at);
                continue;
            };
            counts.configs += 1;
            if (!std.mem.eql(u8, want, try l.d.text(at) orelse "")) {
                std.debug.print("/{s} is not that of its generation\n", .{at});
                return error.WrongConfiguration;
            }
        }
    }

    /// What the state names is whole, and so is what runs.
    fn sane(l: *Life) !void {
        var c = l.client();
        for (try c.verify()) |b| {
            std.debug.print("{s}\n", .{b});
            return error.Damaged;
        }
        const s = try c.loadState();
        for ([_]zpkg.state.Generation{ s.target, s.good }) |g| if (g.number != 0) {
            for ((try c.loadDatabase(g)).packages) |p| if ((try c.checkPackage(p)).len != 0) return error.NamedIsDamaged;
        };
        const to = if (s.plan == 0) 0 else plan: {
            const text = try l.d.text(try std.fmt.allocPrint(l.a, "zpkg/plan/{d}.json", .{s.plan})) orelse return error.PlanLost;
            break :plan (try std.json.parseFromSliceLeaky(struct { to: u64 }, l.a, text, .{ .ignore_unknown_fields = true })).to;
        };
        for ([_]u64{ s.booted, s.config, to }) |n| if (n != 0) {
            for ((try c.databaseOf(n)).packages) |p| if ((try c.checkPackage(p)).len != 0) return error.NamedIsDamaged;
        };
        counts.due += @intFromBool(to != 0);
        if (l.d.word and s.plan == 0) {
            // Nobody edits /etc here, so it is that of its generation.
            for (try storesOf(l.d, s.config) orelse return error.NamedIsDamaged) |p| try l.sameConfig(try std.fmt.allocPrint(l.a, "zpkg/store/{s}/", .{p}), "etc");
            // A new file whose length is on the disk and whose content is not counts as edited: a power cut does that.
            counts.taken_for_edits += @intFromBool(l.d.entries("var/lib/zpkg/saved").count() != 0);
        }
        if (!std.mem.eql(u8, "mine", try l.d.text("home/letter") orelse "")) return error.LetterLost;
    }

    /// Somebody or something puts a thing there that zpkg did not write, or damages what no state names.
    fn odd(l: *Life) !void {
        const d = l.d;
        // Where files share blocks, damage to one is damage to another, perhaps to what runs.
        if (!d.word) return;
        const size = d.size;
        d.size = Disk.total;
        defer d.size = size;
        counts.odd += 1;
        const n = 1 + d.r.uintLessThan(u64, 40);
        switch (d.r.uintLessThan(u8, 12)) {
            0 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/gen/0{d}", .{n}), .{ .kind = .dir }, ""),
            1 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/store/{d}-x", .{n}), .{ .kind = .link, .target = "../../home" }, ""),
            2 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/store/0{d}-x-1.0.0", .{n}), .{ .kind = .dir }, ""),
            3 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/store/{d}-y-1.0.0", .{n}), .{ .kind = .file }, "y"),
            4 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/dl/+{d}.zpk", .{n}), .{ .kind = .file }, "x"),
            5 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/dl/{d}.zpk", .{n}), .{ .kind = .file }, "x"),
            6 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/store/{d}-y-1.0.0", .{n}), .{ .kind = .dir }, ""),
            7 => try d.plant(try std.fmt.allocPrint(d.a, "zpkg/gen/{d}", .{n}), .{ .kind = .dir }, ""),
            else => |k| {
                const gens = d.entries("zpkg/gen");
                if (gens.count() == 0) return;
                const name = gens.keys()[d.r.uintLessThan(usize, gens.count())];
                const g = number(name) orelse return;
                // Nor what the other slot names: the newer one may not be flushed.
                for ([_][]const u8{ "zpkg/state.0", "zpkg/state.1" }) |f| if (record(try d.text(f) orelse "")) |o| {
                    for ([_]u64{ o.target, o.good, o.booted, o.config }) |x| if (x == g) return;
                };
                const at = d.look(try std.fmt.allocPrint(d.a, "zpkg/gen/{s}/db.json", .{name})) orelse return;
                if (d.inodes.items[at].kind != .file) return;
                switch (k) {
                    8 => try Disk.setLen(d, at, d.inodes.items[at].now.size / 2),
                    9 => try Disk.write(d, at, 0, "{\"format\":2,\"number\":1}"),
                    10 => try Disk.write(d, at, 0, &@as([20]u8, @splat(0))),
                    else => {
                        try Disk.setLen(d, at, 0);
                        try Disk.write(d, at, 0, "{\"format\":2,\"number\":1}");
                    },
                }
                try Disk.sync(d, at);
            },
        }
    }

    fn free(l: *Life) !bool {
        const d = l.d;
        counts.free += 1;
        const s = try newest(d);
        const go = try mayGo(d);
        const was = try l.seen();
        const fault = d.r.uintLessThan(u8, 6);
        if (fault == 0) d.yes = d.r.uintLessThan(usize, 12);
        if (fault == 1 or fault == 2) {
            d.left = d.r.uintLessThan(usize, 20);
            d.kills = fault == 1;
        }
        if (trace) std.debug.print("  may go {d}; fault {d} left {d}\n", .{ go.count(), fault, d.left });
        const names = [_][]const u8{ "zpkg/dl", "zpkg/gen", "zpkg/store" };
        var before: Names = .empty;
        for (names) |f| for (d.entries(f).keys()) |k| try before.put(l.a, try std.fmt.allocPrint(l.a, "{s}/{s}", .{ f, k }), 0);
        var c = l.client();
        const word = d.word;
        // Configuration that is due may be deleted without asking.
        d.yeses = if (s.plan == 0) 0 else null;
        defer d.yeses = null;
        const n = c.freeLeftovers() catch |e| if (d.hit or d.ran_out) 0 else return e;
        const clean = !d.hit and d.yes > 1 << 40 and s.plan == 0;
        var gone: usize = 0;
        for (before.keys()) |path| {
            const there = d.look(path) != null;
            gone += @intFromBool(!there);
            if (!there and !go.contains(path)) {
                std.debug.print("{s} went\n", .{path});
                return error.WrongDeletion;
            }
            if (!there and !word) return error.WithoutTheWord;
            if (there and go.contains(path) and clean and word) {
                std.debug.print("{s} stayed: {s}\n", .{ path, c.left_alone });
                return error.Stayed;
            }
        }
        if (clean and n != gone) return error.WrongCount;
        counts.exact += @intFromBool(clean and gone != 0);
        counts.gone += gone;
        if (trace) std.debug.print("  gone {d}, off {}, said: {s}\n", .{ gone, d.off, c.left_alone });
        const off = d.off;
        d.yeses = null;
        d.calm();
        if (off) try l.start();
        try l.intact(was, go);
        return !off;
    }

    fn step(l: *Life) !void {
        const d = l.d;
        const r = d.r;
        switch (r.uintLessThan(u8, 14)) {
            0 => return l.start(),
            1 => return l.odd(),
            else => {},
        }
        const all = [_][]const u8{ "hello", "libgreet", "base", "big" };
        const name = all[r.uintLessThan(usize, all.len)];
        const op = r.uintLessThan(u8, 16);
        if (trace) std.debug.print("op {d} {s}\n", .{ op, name });
        if (op <= 7) {
            if (r.uintLessThan(u8, 6) != 0) { // else an older zpkg, which does not know of it
                if (!try l.free()) return;
            }
        }
        // As README asks: e2fsck before gc.
        if (op >= 13 and op < 15 and !d.word and !obey) try d.repair();
        const was = try l.seen();
        // Often there is room for little more than the plan.
        if (r.uintLessThan(u8, 4) == 0) d.size = d.taken() + r.uintLessThan(usize, 24);
        if (r.uintLessThan(u8, 3) != 0) {
            d.left = r.uintLessThan(usize, if (r.boolean()) 30 else 200);
            d.kills = r.uintLessThan(u8, 4) != 0;
        }
        var c = l.client();
        c.even_if_damaged = obey;
        const had = try l.things();
        const named = try newest(d);
        const result: anyerror!void = switch (op) {
            0...4 => if (c.refresh(l.repo.fetcher())) |got| blk: {
                var u = got;
                break :blk if (c.install(&u, &.{.{ .name = name }})) |_| {} else |e| e;
            } else |e| e,
            5...7 => if (c.refresh(l.repo.fetcher())) |got| blk: {
                var u = got;
                break :blk if (c.upgrade(&u)) |_| {} else |e| e;
            } else |e| e,
            8, 9 => if (c.remove(&.{name})) |_| {} else |e| e,
            10 => if (c.rollback(null)) |_| {} else |e| e,
            11, 12 => if (c.confirm()) |_| {} else |e| e,
            13, 14 => if (c.collect()) |_| {} else |e| e,
            else => if (c.activate()) |_| {} else |e| e,
        };
        var collected = op == 13 or op == 14;
        if (result) |_| {} else |e| switch (e) {
            error.UpdatePending, error.NoUpdatePending, error.NotBootedYet, error.LoaderNotSeen, error.NoSuchGeneration, error.NotInstalled, error.StillNeeded, error.Unsatisfiable => {},
            error.NotSound => if (d.word or !collected) return e,
            else => if (!d.hit and !(d.ran_out and e == error.NoSpaceLeft)) {
                std.debug.print("op {d}: {t}, hit {}, ran out {}\n", .{ op, e, d.hit, d.ran_out });
                return error.Unexpected;
            },
        }
        // Whoever finds the disk full leaves nothing, where the kernel lets it go.
        if (result) |_| {} else |e| if (e == error.NoSpaceLeft and !d.hit and d.word and std.meta.eql(.{ named.target, named.plan }, .{ (try newest(d)).target, (try newest(d)).plan }))
            for ((try l.things()).keys()) |k| if (!had.contains(k)) {
                std.debug.print("{s} is left after op {d}\n", .{ k, op });
                return error.LeftBehind;
            };
        counts.taken_for_edits += @intFromBool(d.word and c.saved.items.len + c.unsaved.items.len != 0);
        const ran_out = d.ran_out or c.configuration_due;
        if (d.off) try l.start() else d.calm();
        if (ran_out) {
            counts.full += 1;
            // Whoever reads "the disk is full" runs gc, or makes room.
            if (r.boolean() and (d.word or obey)) {
                var c2 = l.client();
                c2.even_if_damaged = obey;
                if (r.boolean()) d.left = r.uintLessThan(usize, 40);
                d.kills = true;
                if (c2.collect()) |_| {
                    if (!d.off and c2.configuration_due != (try c2.configDue(try c2.loadState()) == .yes)) return error.Untold;
                } else |e| if (!d.hit and e != error.NoSpaceLeft) return e;
                collected = true;
                if (d.off) try l.start() else d.calm();
            } else d.size = @min(Disk.total - 500, d.size + 60);
        }
        if (!collected) try l.intact(was, .empty);
    }

    /// Each generation that was whole can be gone back to.
    fn back(l: *Life) !void {
        var c = l.client();
        const s = try c.loadState();
        if (s.status == .trial) return;
        for (try world.whole(l.a, &c)) |name| {
            const n = try std.fmt.parseInt(u64, name, 10);
            // `rollback` takes it for the one before when both are the same.
            if (n == s.target.number) continue;
            var other = try l.d.copy(l.a);
            other.size = Disk.total - 100;
            var m: Life = l.*;
            m.d = &other;
            var c1 = m.client();
            counts.back += 1;
            if (c1.rollback(n)) |_| {} else |e| if (e != error.LoaderNotSeen) return e;
            if ((try c1.verify()).len != 0) return error.Damaged;
        }
    }
};

fn life(gpa: Allocator, seed: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var d: Disk = try .init(a, r, 1000);
    var l: Life = .{ .a = a, .d = &d, .repo = try .init(a), .loader = r.boolean() };
    var published: usize = 1 + r.uintLessThan(usize, 5);
    try l.repo.publish(catalogue[0..published]);
    for ([_][]const u8{ "run", "etc", "home" }) |f| try d.fs().mkdirNew(f);
    try d.fs().syncDir("");
    try d.plant("home/letter", .{ .kind = .file }, "mine");
    var c = l.client();
    try c.setUp(l.repo.root);
    try l.start();
    d.size = d.taken() + 20 + r.uintLessThan(usize, 250);
    for (0..30) |n| {
        errdefer std.debug.print("seed {d}, step {d}\n", .{ seed, n });
        if (published < catalogue.len and r.uintLessThan(u8, 3) == 0) {
            try l.repo.publish(catalogue[published .. published + 1]);
            published += 1;
        }
        try l.step();
        if (trace) try l.tell(n);
        try l.sane();
    }
    errdefer std.debug.print("seed {d}, at the end\n", .{seed});
    try l.back();
}

/// How gc's deletions could be flushed.
const Flush = enum { none, tops_at_end, each, each_and_next, next, zpkg };

/// gc, stopped at a change or not; then, the machine still on, an install; then the power fails, and only what was
/// flushed is there. Returns how many blocks two files have, or null when gc was done before `stop`.
fn afterGc(gpa: Allocator, how: Flush, stop: ?usize, fails: bool) !?usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    var d: Disk = try .init(a, prng.random(), Disk.total);
    var l: Life = .{ .a = a, .d = &d, .repo = try .init(a), .loader = false };
    try l.repo.publish(&.{ world.hello1, world.lib1 });
    for ([_][]const u8{ "run", "etc" }) |f| try d.fs().mkdirNew(f);
    try d.fs().syncDir("");
    var c = l.client();
    try c.setUp(l.repo.root);
    var u = try c.refresh(l.repo.fetcher());
    _ = try c.install(&u, &.{.{ .name = "hello" }});
    for ([_]world.Spec{ world.lib2, world.hello2 }) |s| {
        try l.repo.publish(&.{s});
        u = try c.refresh(l.repo.fetcher());
        _ = try c.upgrade(&u);
    }
    // Only gc's own deletions are looked at.
    try flushAll(&d, 0);

    d.flush_each = how == .each or how == .each_and_next;
    if (stop) |n| d.left = n;
    d.kills = !fails;
    if (c.collect()) |_| {} else |e| if (!d.hit) return e;
    if (stop != null and !d.hit) return null;
    d.calm();
    d.flush_each = false;
    if (how == .tops_at_end and stop == null) for ([_][]const u8{ "zpkg/gen", "zpkg/store", "zpkg/plan", "zpkg/dl" }) |f| try d.fs().syncDir(f);
    if (how == .next or how == .each_and_next) try flushAll(&d, 0);
    // What zpkg itself does first, in a run of its own.
    if (how == .zpkg) {
        var c2 = l.client();
        _ = try c2.refresh(l.repo.fetcher());
    }

    // The next operation: a file in a folder that gc deletes nothing from, as meta/ and /etc are.
    const f = try d.fs().createNew("etc/new", 0o644);
    try d.fs().write(f, 0, &@as([bs * 100]u8, @splat('n')));
    try d.fs().sync(f);
    try d.fs().syncDir("etc");
    try d.restartWith(1);
    return try d.mount();
}
fn flushAll(d: *Disk, at: u32) !void {
    const n = &d.inodes.items[at];
    n.safe_names = try n.names.clone(d.a);
    for (n.names.values()) |i| try flushAll(d, i);
}

test "which flushes keep gc's deletions from coming back with blocks of others" {
    for (std.enums.values(Flush)) |how| {
        std.debug.print("{t}: gc done: {?d} blocks twice", .{ how, try afterGc(std.testing.allocator, how, null, false) });
        for ([_]bool{ false, true }) |fails| {
            var stops: usize = 0;
            var bad: usize = 0;
            var worst: usize = 0;
            while (try afterGc(std.testing.allocator, how, stops, fails)) |n| : (stops += 1) {
                bad += @intFromBool(n != 0);
                worst = @max(worst, n);
            }
            std.debug.print("; {s} at each of {d} changes: {d} bad, at most {d} blocks", .{ if (fails) "an error" else "killed", stops, bad, worst });
        }
        std.debug.print("\n", .{});
    }
}

var confs: struct { cuts: usize = 0, full: usize = 0, edits: usize = 0, saved: usize = 0, back: usize = 0, rubbish: usize = 0, whole: usize = 0 } = .{};

/// What a configuration file may hold: lengths about the borders of sectors, and pieces that versions share.
fn someConfig(a: Allocator, r: std.Random) !?[]const u8 {
    if (r.uintLessThan(u8, 8) == 0) return null;
    const near = [_]usize{ 0, 1, 512, 1024, 1536, 2048, 4096 };
    const out = try a.alloc(u8, near[r.uintLessThan(usize, near.len)] + r.uintLessThan(usize, if (r.boolean()) 3 else 700));
    for (0..(out.len + 255) / 256) |k| @memset(out[k * 256 .. @min(out.len, k * 256 + 256)], "abc\x00"[r.uintLessThan(usize, 4)]);
    return out;
}

/// Which bytes, and how often in a row.
fn outline(text: ?[]const u8) void {
    const t = text orelse return std.debug.print("[none] ", .{});
    std.debug.print("[{d}:", .{t.len});
    var at: usize = 0;
    while (at < t.len) {
        const from = at;
        while (at < t.len and t[at] == t[from]) at += 1;
        std.debug.print(" {d}x{x}", .{ at - from, t[from] });
    }
    std.debug.print("] ", .{});
}

/// One configuration file on its way through versions, with cuts, full disks and edits.
fn confLife(gpa: Allocator, seed: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var d: Disk = try .init(a, r, Disk.total);
    d.zeroed = r.boolean();
    var l: Life = .{ .a = a, .d = &d, .repo = try .init(a), .loader = false };
    for ([_][]const u8{ "run", "etc", "home" }) |f| try d.fs().mkdirNew(f);
    try d.fs().syncDir("");
    errdefer std.debug.print("seed {d}, zeroed {}\n", .{ seed, d.zeroed });
    var published: usize = 0;
    var edits: std.ArrayList([]const u8) = .empty;
    for (0..12) |n| {
        if (n == 0 or (published < 5 and r.boolean())) {
            published += 1;
            const items: []const world.Item = if (try someConfig(a, r)) |x| try a.dupe(world.Item, &.{ .{ .path = "etc/x.conf", .content = x }, .{ .path = "bin/x", .content = "x" } }) else &.{.{ .path = "bin/x", .content = "x" }};
            try l.repo.publish(&.{world.spec("conf", try std.fmt.allocPrint(a, "{d}.0.0", .{published}), &.{}, try a.dupe(world.Item, items))});
        }
        var c = l.client();
        if (n == 0) {
            try c.setUp(l.repo.root);
            var u = try c.refresh(l.repo.fetcher());
            _ = try c.install(&u, &.{.{ .name = "conf" }});
            continue;
        }
        if (r.uintLessThan(u8, 3) != 0) {
            d.left = r.uintLessThan(usize, 90);
            d.kills = r.uintLessThan(u8, 4) != 0;
        }
        if (r.uintLessThan(u8, 3) == 0) d.size = d.taken() + r.uintLessThan(usize, 40);
        const op = r.uintLessThan(u8, 4);
        const result: anyerror!void = switch (op) {
            0 => if (c.activate()) |_| {} else |e| e,
            1 => if (c.rollback(null)) |_| {} else |e| e,
            else => if (c.refresh(l.repo.fetcher())) |got| blk: {
                var u = got;
                break :blk if (c.upgrade(&u)) |_| {} else |e| e;
            } else |e| e,
        };
        confs.back += @intFromBool(op == 1);
        confs.full += @intFromBool(d.ran_out);
        if (result) |_| {} else |e| if (!d.hit and !(d.ran_out and e == error.NoSpaceLeft) and e != error.NoSuchGeneration) return e;
        // On a full disk, too, the file is one whole version, once zpkg has had a try at it.
        if (d.ran_out and !d.hit) {
            const s = try newest(&d);
            const is = try d.text("etc/x.conf");
            var whole = is == null;
            for ([_]u64{ s.target, s.good, s.config }) |g| if (g != 0) for ((try storesOf(&d, g)).?) |x| if (try d.text(try std.fmt.allocPrint(a, "zpkg/store/{s}/etc/x.conf", .{x}))) |t| {
                whole = whole or std.mem.eql(u8, t, is orelse "");
            };
            for (edits.items) |e| whole = whole or std.mem.eql(u8, e, is orelse "");
            if (!whole) return error.HalfAFile;
            confs.whole += 1;
        }
        d.size = Disk.total;
        if (d.off) {
            try d.restart();
            confs.cuts += 1;
            // Here a deleted name can come back; that is not what is looked at.
            if (!d.word) try d.repair();
        } else d.calm();
        // While it is due, a person writes something that no version and no cut can give.
        if (r.uintLessThan(u8, 4) == 0 and (try newest(&d)).plan != 0) if (d.look("etc/x.conf")) |i| {
            const text = try d.text("etc/x.conf") orelse return error.NoFile;
            if (text.len != 0) {
                try Disk.write(&d, i, r.uintLessThan(usize, text.len), "Z");
                try Disk.sync(&d, i);
                try edits.append(a, (try d.text("etc/x.conf")).?);
                confs.edits += 1;
            }
        };
        if (trace) {
            const s = try newest(&d);
            std.debug.print("step {d} op {d}, {any}: target {d} good {d} config {d} plan {d}; /etc: ", .{ n, op, result, s.target, s.good, s.config, s.plan });
            outline(try d.text("etc/x.conf"));
            for ([_]u64{ s.target, s.good, s.config }) |g| if (g != 0) for ((try storesOf(&d, g)).?) |p| outline(try d.text(try std.fmt.allocPrint(a, "zpkg/store/{s}/etc/x.conf", .{p})));
            std.debug.print("\n", .{});
        }
        c = l.client();
        if (r.uintLessThan(u8, 3) == 0) {
            d.size = d.taken() + r.uintLessThan(usize, 6);
            const start = try d.text("etc/x.conf");
            const s = try newest(&d);
            if (c.activate()) |_| {} else |e| {
                if (e != error.NoSpaceLeft) return e;
                const is = try d.text("etc/x.conf");
                var whole = is == null or (start != null and std.mem.eql(u8, start.?, is.?) and c.unsaved.items.len + c.saved.items.len + edits.items.len != 0);
                for ([_]u64{ s.target, s.good, s.config }) |g| if (g != 0) for ((try storesOf(&d, g)).?) |x| if (try d.text(try std.fmt.allocPrint(a, "zpkg/store/{s}/etc/x.conf", .{x}))) |t| {
                    whole = whole or std.mem.eql(u8, t, is orelse "");
                };
                if (!whole and d.zeroed) return error.HalfAFile;
                confs.whole += 1;
            }
            d.size = Disk.total;
            d.calm();
            c = l.client();
        }
        _ = try c.activate();
        const s = try newest(&d);
        if (s.plan != 0 or s.config != s.target) return error.StillDue;
        var want: ?[]const u8 = null;
        for ((try storesOf(&d, s.target)).?) |p| want = try d.text(try std.fmt.allocPrint(a, "zpkg/store/{s}/etc/x.conf", .{p}));
        const is = try d.text("etc/x.conf");
        // Every edit is somewhere: in its place, or saved.
        for (edits.items) |e| if (is == null or !std.mem.eql(u8, e, is.?)) {
            var found = false;
            for (d.entries(zpkg.client.saved_dir).keys()) |k| {
                const t = try d.text(try std.fmt.allocPrint(a, "{s}/{s}/etc/x.conf", .{ zpkg.client.saved_dir, k })) orelse continue;
                found = found or std.mem.eql(u8, t, e);
            }
            if (!found) return error.EditLost;
        };
        const mine = is != null and edits.items.len != 0 and std.mem.eql(u8, is.?, edits.items[edits.items.len - 1]);
        const same = if (want) |w| is != null and std.mem.eql(u8, w, is.?) else is == null;
        if (!same and !mine) {
            std.debug.print("step {d}: {?d} bytes, not {?d}; config {d}\n", .{ n, if (is) |x| x.len else null, if (want) |x| x.len else null, s.config });
            return error.WrongConfiguration;
        }
        if (mine) return; // From here on it is the person's.
        const kept = d.entries(zpkg.client.saved_dir).count();
        confs.saved += @intFromBool(kept != 0);
        if (kept != 0 and edits.items.len == 0) {
            if (d.zeroed) return error.NobodyEdited;
            confs.rubbish += 1;
        }
    }
}

test "second opinion: a configuration file is one whole version after any cut, and no edit is lost" {
    for (0..2000) |seed| try confLife(std.testing.allocator, seed);
    errdefer std.debug.print("{any}\n", .{confs});
    try std.testing.expect(confs.cuts > 100 and confs.full > 100 and confs.edits > 20 and confs.saved > 10);
}

test "second opinion: nothing but leftovers goes, in the lives of 300 machines" {
    for (0..300) |seed| try life(std.testing.allocator, seed);
    std.debug.print("{any}\n", .{counts});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = try std.fmt.parseInt(u64, args[1], 10);
    const seconds = try std.fmt.parseInt(i64, args[2], 10);
    const conf = args.len > 3 and std.mem.eql(u8, args[3], "conf");
    obey = args.len > 3 and !conf;
    if (seconds == 0) {
        trace = true;
        return (if (conf) confLife(init.gpa, first) else life(init.gpa, first)) catch |e| {
            if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
            return e;
        };
    }
    const t0 = std.Io.Clock.awake.now(init.io).nanoseconds;
    var seed = first;
    var bad: usize = 0;
    while (@divFloor(std.Io.Clock.awake.now(init.io).nanoseconds - t0, std.time.ns_per_s) < seconds) : (seed += 1) (if (conf) confLife(init.gpa, seed) else life(init.gpa, seed)) catch |e| {
        std.debug.print("{t}\n", .{e});
        if (seconds < 2) if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
        bad += 1;
        if (!obey) break;
    };
    std.debug.print("{d} lives from {d}, {d} bad; {any}\n", .{ seed - first, first, bad, counts });
    if (conf) std.debug.print("{any}\n", .{confs});
    // Whoever runs several counts only those that ended well.
    if (bad != 0) return error.BadLives;
}
