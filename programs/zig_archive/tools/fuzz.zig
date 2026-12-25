//! Damages archives and reads them, with every buffer directly before or after a page that
//! faults when touched. What can be read is written as pax and has to be the same when it
//! is read again. usage: fuzz SECONDS SEED FILE...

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
    const args = try init.minimal.args.toSlice(arena);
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
        run(gpa, random, b, &n) catch |e| {
            std.debug.print("run {d}, state {any}: {s}\n", .{ n.runs, seed, @errorName(e) });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "found", .data = b });
            return e;
        };
    }
    std.debug.print("{d} runs, {d} entries, {d} read to the end, {d} written again\n", .{ n.runs, n.entries, n.whole, n.again });
}

fn damage(r: std.Random, b: []u8) void {
    if (b.len < 16) return;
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
