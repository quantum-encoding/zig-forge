//! Damages archives and reads them, with every buffer directly before or after a page that
//! faults when touched. What can be read is written as pax and has to be the same when it
//! is read again. usage: fuzz SECONDS SEED FILE...
//! With -x DIR in front, they are extracted, any links included, into one directory after the
//! other in DIR, on top of what the ones before have left. Nothing else in DIR may change.

const std = @import("std");
const archive = @import("archive");
const guard = @import("guard");
const tar = archive.tar;
const cpio = archive.cpio;
const Allocator = std.mem.Allocator;

const Count = struct { runs: u64 = 0, entries: u64 = 0, whole: u64 = 0, again: u64 = 0 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var args: []const []const u8 = @ptrCast(try init.minimal.args.toSlice(arena));
    var into: ?std.Io.Dir = null;
    if (args.len > 3 and std.mem.eql(u8, args[1], "-x")) {
        into = try std.Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
        try into.?.writeFile(io, .{ .sub_path = "outside", .data = canary });
        args = args[2..];
    }
    if (args.len < 4) return error.Usage;
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const random = prng.random();
    var files: std.ArrayList([]const u8) = .empty;
    for (args[3..]) |p| try files.append(arena, try std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)));
    var n: Count = .{};
    const start = std.Io.Clock.awake.now(io);
    while (n.runs % 64 != 0 or start.untilNow(io, .awake).toSeconds() < seconds) : (n.runs += 1) {
        const from = files.items[random.uintLessThan(usize, files.items.len)];
        const at_end = random.boolean();
        const gpa = if (at_end) comptime guard.Place.end.allocator() else comptime guard.Place.start.allocator();
        const b = try gpa.dupe(u8, from[0..if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(usize, from.len) else from.len]);
        defer gpa.free(b);
        const seed = prng.s;
        damage(random, b);
        (if (into) |d| extracted(gpa, io, d, b, &n) else run(gpa, random, b, &n)) catch |e| {
            std.debug.print("run {d}, state {any}: {s}\n", .{ n.runs, seed, @errorName(e) });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "found", .data = b });
            return e;
        };
    }
    std.debug.print("{d} runs, {d} entries, {d} read to the end, {d} written again\n", .{ n.runs, n.entries, n.whole, n.again });
}

fn damage(r: std.Random, b: []u8) void {
    if (b.len < 16) return;
    if (std.mem.startsWith(u8, b, "PK")) return damageZip(r, b);
    const interesting = [_][]const u8{ "\x80", "\xff", "\x00", "7", "0", "9", " ", "=", "\n", "/", "..", "x", "L", "K", "g", "S", "1", "2", "5", "FFFFFFFF", "00000000", "070701", "path", "size", "TRAILER!!!" };
    const fields = [_]usize{ 0, 100, 124, 136, 148, 156, 257, 345, 386, 398, 482, 483, 504 };
    for (0..r.uintAtMost(usize, 5)) |_| {
        const at = r.uintLessThan(usize, b.len);
        switch (r.uintLessThan(u8, 5)) {
            0 => b[at] = r.int(u8),
            1, 2 => {
                const s = interesting[r.uintLessThan(usize, interesting.len)];
                // Where a header begins, more often than chance would have it.
                const p = if (r.boolean()) at else @min(at / 512 * 512 + fields[r.uintLessThan(usize, fields.len)], b.len - 1);
                const k = @min(s.len, b.len - p);
                @memcpy(b[p..][0..k], s[0..k]);
            },
            3 => if (b.len >= 1024) {
                const x = r.uintLessThan(usize, b.len / 512);
                const y = r.uintLessThan(usize, b.len / 512);
                if (x != y) @memcpy(b[x * 512 ..][0..512], b[y * 512 ..][0..512]);
            },
            else => b[at] ^= @as(u8, 1) << r.int(u3),
        }
    }
    // Or nearly every run would end at a checksum.
    var i: usize = 0;
    if (r.uintLessThan(u8, 10) > 0) while (i + 512 <= b.len) : (i += 512) {
        const h = b[i..][0..512];
        if (!std.mem.startsWith(u8, h[257..], "ustar")) continue;
        @memset(h[148..156], ' ');
        var sum: u32 = 0;
        for (h) |c| sum += c;
        std.mem.writeInt(u8, h[154..155], 0, .little);
        for (0..6) |k| h[153 - k] = '0' + @as(u8, @truncate(sum >> @intCast(3 * k) & 7));
    };
}

fn run(gpa: Allocator, random: std.Random, b: []const u8, n: *Count) !void {
    if (std.mem.startsWith(u8, b, "PK")) return runZip(gpa, random, b, n);
    if (std.mem.startsWith(u8, b, "07070")) return runCpio(gpa, random, b, n);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: tar.Writer = .init(gpa, &out.writer, .{});
    defer w.deinit();
    var h1: std.hash.Wyhash = .init(0);
    var written: u64 = 0;
    {
        var in: std.Io.Reader = .fixed(b);
        var r: tar.Reader = .init(gpa, &in, .{ .limits = .{ .segments = 5000 } });
        defer r.deinit();
        const buf = try gpa.alloc(u8, 1 + random.uintLessThan(usize, 1500));
        defer gpa.free(buf);
        while (r.next() catch |e| return if (e == error.OutOfMemory) e else {}) |e| {
            n.entries += 1;
            var x = e;
            x.sparse = null;
            x.records = &.{};
            x.size = 0;
            const ok = if (w.begin(x)) true else |err| switch (err) {
                error.DoesNotFit, error.BadEntry => false,
                else => return err,
            };
            if (ok) {
                hash(&h1, e);
                written += 1;
            }
            var size: u64 = 0;
            while (true) {
                size += r.skipHole();
                const k = r.read(buf) catch |err| return if (err == error.OutOfMemory) err else {};
                if (k == 0) break;
                size += k;
            }
            if (size != e.size) return error.OtherSize;
        }
        n.whole += 1;
    }
    try w.finish();
    var in: std.Io.Reader = .fixed(out.written());
    var r: tar.Reader = .init(gpa, &in, .{});
    defer r.deinit();
    var h2: std.hash.Wyhash = .init(0);
    while (try r.next()) |e| {
        hash(&h2, e);
        written -= 1;
    }
    if (written != 0 or h1.final() != h2.final()) return error.OtherEntries;
    n.again += 1;
}

fn hash(h: *std.hash.Wyhash, e: tar.Entry) void {
    h.update(std.mem.trimEnd(u8, e.name, "/"));
    h.update("|");
    h.update(e.link);
    h.update("|");
    h.update(e.uname);
    h.update("|");
    h.update(e.gname);
    std.hash.autoHash(h, .{ e.kind, e.mode, e.uid, e.gid, e.mtime, e.atime, e.ctime, e.major, e.minor });
}

fn runCpio(gpa: Allocator, random: std.Random, b: []const u8, n: *Count) !void {
    var in: std.Io.Reader = .fixed(b);
    var r: cpio.Reader = .init(gpa, &in, .{ .trailing = .join });
    defer r.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: cpio.Writer = .init(&out.writer, .{});
    const buf = try gpa.alloc(u8, 1 + random.uintLessThan(usize, 1500));
    defer gpa.free(buf);
    var written: u64 = 0;
    while (r.next() catch |e| return if (e == error.OutOfMemory) e else {}) |e| {
        n.entries += 1;
        const ok = if (w.begin(e)) true else |err| if (err == error.BadEntry) false else return err;
        written += @intFromBool(ok);
        while (true) {
            const k = r.read(buf) catch |err| return if (err == error.OutOfMemory) err else {};
            if (k == 0) break;
            if (ok) try w.write(buf[0..k]);
        }
    }
    n.whole += 1;
    try w.finish();
    var in2: std.Io.Reader = .fixed(out.written());
    var r2: cpio.Reader = .init(gpa, &in2, .{});
    defer r2.deinit();
    while (try r2.next()) |_| written -= 1;
    if (written != 0) return error.OtherEntries;
    n.again += 1;
}

/// Mostly in the headers, which are few of the bytes.
fn damageZip(r: std.Random, b: []u8) void {
    for (0..r.uintAtMost(usize, 3)) |_| {
        var at = r.uintLessThan(usize, b.len);
        if (r.uintLessThan(u8, 4) > 0) if (std.mem.indexOfPos(u8, b, at, "PK")) |i| {
            at = @min(b.len - 1, i + r.uintLessThan(usize, 60));
        };
        switch (r.uintLessThan(u8, 6)) {
            0 => b[at] = r.int(u8),
            1 => b[at] = ([_]u8{ 0, 1, 8, 93, 0xff })[r.uintLessThan(usize, 5)],
            2 => @memset(b[at..][0..@min(b.len - at, 4)], 0xff),
            3 => b[at] +%= 1,
            4 => b[at] -%= 1,
            else => b[at] ^= @as(u8, 1) << r.int(u3),
        }
    }
}

fn runZip(gpa: Allocator, random: std.Random, b: []const u8, n: *Count) !void {
    const zip = archive.zip;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: zip.Writer = .init(gpa, &out.writer);
    defer w.deinit();
    var z = zip.Reader.init(gpa, .fixed(&b), .{ .max_window = 1 << 23, .allow_trailing = random.boolean() }) catch |e| return if (e == error.OutOfMemory) e else {};
    defer z.deinit();
    var kept: std.ArrayList(*const zip.Entry) = .empty;
    defer kept.deinit(gpa);
    var whole = true;
    for (z.entries) |*e| {
        n.entries += 1;
        const data = z.readAlloc(gpa, e, 1 << 20) catch |err| {
            if (err == error.OutOfMemory) return err;
            whole = false;
            continue;
        };
        defer gpa.free(data);
        if (data.len != e.size or std.hash.Crc32.hash(data) != e.crc) return error.OtherSize;
        const k = e.kind();
        const x: zip.New = .{
            .name = e.name,
            .kind = switch (k) {
                .file => .file,
                .dir => .dir,
                .symlink => .symlink,
                .other => continue,
            },
            .mode = if (e.mode()) |m| @truncate(m) else null,
            .mtime = e.mtime(),
            .method = random.enumValue(@FieldType(zip.New, "method")),
            .level = 1,
        };
        if (k == .file and random.boolean()) {
            w.begin(x, if (random.boolean()) data.len else null) catch |err| if (err == error.BadEntry) continue else return err;
            try w.write(data);
            try w.end();
        } else w.add(x, data) catch |err| if (err == error.BadEntry) continue else return err;
        try kept.append(gpa, e);
    }
    _ = z.unlisted() catch |e| if (whole) return e;
    n.whole += @intFromBool(whole);
    try w.finish("");
    const written: []const u8 = out.written();
    var z2: zip.Reader = try .init(gpa, .fixed(&written), .{});
    defer z2.deinit();
    if (z2.entries.len != kept.items.len or try z2.unlisted() != 0) return error.OtherEntries;
    for (z2.entries, kept.items) |*x, e| {
        // Without UTF-8's flag the bytes are the same, as this archive is from Unix.
        if (!std.mem.eql(u8, x.name, e.name) or x.kind() != e.kind() or x.size != e.size or x.crc != e.crc or x.mtime() != e.mtime() and (e.mtime() orelse -1) >= 0 and e.mtime().? < 1 << 31) return error.OtherEntries;
        gpa.free(try z2.readAlloc(gpa, x, 1 << 20));
    }
    n.again += 1;
}

const canary = "untouched";

fn extracted(gpa: Allocator, io: std.Io, dir: std.Io.Dir, b: []const u8, n: *Count) !void {
    var name: [20]u8 = undefined;
    const sub = try std.fmt.bufPrint(&name, "in{d}", .{n.runs / 500});
    dir.createDir(io, sub, .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;
    const root = try dir.openDir(io, sub, .{});
    defer root.close(io);
    var x: archive.extract.Extractor = .init(gpa, io, root, .{ .existing = .replace, .special = .skip, .links = .any, .max_total = 1 << 20, .max_file = 1 << 20 });
    defer x.deinit();
    var in: std.Io.Reader = .fixed(b);
    const r = if (std.mem.startsWith(u8, b, "PK")) blk: {
        var z = archive.zip.Reader.init(gpa, .fixed(&b), .{ .max_window = 1 << 23 }) catch return;
        defer z.deinit();
        break :blk x.addZip(&z);
    } else if (std.mem.startsWith(u8, b, "07070")) blk: {
        var c: cpio.Reader = .init(gpa, &in, .{ .trailing = .join });
        defer c.deinit();
        break :blk x.addCpio(&c);
    } else blk: {
        var t: tar.Reader = .init(gpa, &in, .{ .limits = .{ .segments = 5000 } });
        defer t.deinit();
        break :blk x.addTar(&t);
    };
    n.whole += @intFromBool(if (r) true else |_| false);
    // Also after an error, for what waits until then.
    n.again += @intFromBool(if (x.finish()) true else |_| false);
    n.entries += x.entries;
    var buf: [20]u8 = undefined;
    if (!std.mem.eql(u8, try dir.readFile(io, "outside", &buf), canary)) return error.Changed;
    var it = dir.iterate();
    var others: u64 = 0;
    while (try it.next(io)) |e| others += @intFromBool(!std.mem.startsWith(u8, e.name, "in"));
    const st = try dir.statFile(io, "outside", .{});
    if (others != 1 or st.nlink != 1) return error.Escaped;
}
