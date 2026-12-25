//! Damaged and made-up patches: fuzz SECONDS SEED OLD NEW [BSDIFF]
//!
//! Patches from OLD to NEW, whole and with a damaged body that is compressed again, have to
//! give NEW or an error, in pieces as well as at once. All memory ends directly before a page
//! that faults when touched, or begins directly after one.

const std = @import("std");
const delta = @import("delta");
const guard = @import("guard");
const format = delta.format;

const Result = struct { size: usize, right: bool, failure: ?anyerror };

fn damage(r: std.Random, b: []u8, from: usize) []u8 {
    var n = b.len;
    for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
        if (n <= from) break;
        const i = from + r.uintLessThan(usize, if (r.boolean()) n - from else @min(n - from, 200));
        switch (r.uintLessThan(u8, 6)) {
            0 => b[i] = r.int(u8),
            1 => b[i] ^= @as(u8, 1) << r.int(u3),
            2 => b[i] = ([_]u8{ 0, 1, 127, 128, 255 })[r.uintLessThan(usize, 5)],
            3 => @memset(b[i..@min(n, i + 9)], 255),
            4 => {
                const k = @min(r.uintAtMost(usize, 30), n - i);
                const j = from + r.uintAtMost(usize, n - k - from);
                @memmove(b[j..][0..k], b[i..][0..k]);
            },
            else => if (r.uintLessThan(u8, 4) == 0) {
                n = i;
            },
        }
    }
    return b[0..n];
}

/// Room for the largest window each time would take most of the time.
const window = 15;

fn apply(gpa: std.mem.Allocator, old: []const u8, patch: []const u8, new: []const u8, r: ?std.Random) !Result {
    var a: delta.Applier = delta.Applier.init(gpa, .of(&old), .{ .result_max = 1 << 24, .window_log_max = window }) catch |e| return .{ .size = 0, .right = false, .failure = e };
    defer a.deinit();
    const out = try gpa.alloc(u8, if (r) |x| x.intRangeAtMost(usize, 1, 9000) else 1 << 16);
    defer gpa.free(out);
    var res: Result = .{ .size = 0, .right = true, .failure = null };
    var from: usize = 0;
    while (true) {
        const n = if (r) |x| @min(patch.len - from, x.intRangeAtMost(usize, 1, 5000)) else patch.len - from;
        const s = a.apply(patch[from..][0..n], out) catch |e| {
            res.failure = e;
            return res;
        };
        if (s.in > n or s.out > out.len) @panic("more than there was");
        if (res.size + s.out > new.len or !std.mem.eql(u8, new[res.size..][0..s.out], out[0..s.out])) res.right = false;
        res.size += s.out;
        from += s.in;
        if (s.in == 0 and s.out == 0 and from == patch.len) {
            a.finish() catch |e| {
                res.failure = e;
            };
            return res;
        }
    }
}

fn bspatch(gpa: std.mem.Allocator, old: []const u8, patch: []const u8, new: []const u8) !void {
    var b: delta.Bsdiff = delta.Bsdiff.init(gpa, .of(&old), .of(&patch), .{ .result_max = 1 << 22, .expected = .{ .size = new.len, .hash = format.hashOf(new) } }) catch return;
    defer b.deinit();
    const out = try gpa.alloc(u8, 3001);
    defer gpa.free(out);
    var size: usize = 0;
    while (true) {
        const s = b.read(out) catch return;
        size += s.out;
        if (s.done) return if (size != new.len) @panic("wrong size");
        if (s.out == 0) @panic("nothing happens");
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const r = prng.random();
    const cwd = std.Io.Dir.cwd();
    const old = try cwd.readFileAlloc(init.io, args[3], init.arena.allocator(), .limited(1 << 20));
    const new = try cwd.readFileAlloc(init.io, args[4], init.arena.allocator(), .limited(1 << 20));
    const bs: ?[]u8 = if (args.len > 5) try cwd.readFileAlloc(init.io, args[5], init.arena.allocator(), .limited(1 << 20)) else null;

    const small_old = old[0..@min(old.len, 9000)];
    const small_new = new[0..@min(new.len, 9500)];
    const patch = try delta.diff(gpa, small_old, small_new, .{ .level = 3, .window_log = window });
    defer gpa.free(patch);
    const body = try delta.zstd.decompressAlloc(gpa, patch[format.header_len..], 1 << 24, .{});
    defer gpa.free(body);

    const start = std.Io.Clock.awake.now(init.io);
    var rounds: usize = 0;
    var accepted: usize = 0;
    var reasons: std.StringArrayHashMapUnmanaged(usize) = .empty;
    defer reasons.deinit(gpa);
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() < seconds) : (rounds += 1) {
        const edge = if (r.boolean()) comptime guard.Place.end.allocator() else comptime guard.Place.start.allocator();
        if (bs) |b| if (rounds % 4 == 0) {
            const c = try edge.dupe(u8, b);
            defer edge.free(c);
            const o = try edge.dupe(u8, old);
            defer edge.free(o);
            try bspatch(edge, o, damage(r, c, r.uintLessThan(usize, 200)), new);
            continue;
        };
        const c = switch (rounds % 4) {
            1 => blk: {
                const b = try gpa.dupe(u8, patch);
                defer gpa.free(b);
                break :blk try edge.dupe(u8, damage(r, b, 0));
            },
            else => blk: {
                const b = try gpa.dupe(u8, body);
                defer gpa.free(b);
                const z = try delta.zstd.compressAlloc(gpa, damage(r, b, 0), .{ .level = 1 });
                defer gpa.free(z);
                break :blk try std.mem.concat(edge, u8, &.{ patch[0..format.header_len], z });
            },
        };
        defer edge.free(c);
        const o = try edge.dupe(u8, small_old);
        defer edge.free(o);
        const x = try apply(edge, o, c, small_new, null);
        const y = try apply(edge, o, c, small_new, r);
        if ((x.failure == null) != (y.failure == null)) @panic("not the same in pieces");
        if (x.failure == null) {
            if (!x.right or x.size != small_new.len) @panic("a wrong result was accepted");
            accepted += 1;
        }
        const e = try reasons.getOrPutValue(gpa, if (x.failure) |f| @errorName(f) else "accepted", 0);
        e.value_ptr.* += 1;
        // Three versions of a text with few different lines.
        if (rounds % 4 == 3) {
            var t: [3][]u8 = undefined;
            for (&t) |*x_| x_.* = try edge.alloc(u8, r.uintAtMost(usize, 400));
            defer for (t) |x_| edge.free(x_);
            for (t) |x_| for (x_, 0..) |*b, i| {
                b.* = if (x_.ptr != t[0].ptr and i < t[0].len and r.uintLessThan(u8, 20) > 0) t[0][i] else "a\r{ \n\n\n"[r.uintLessThan(usize, 7)];
            };
            const style: delta.text.Style = @fromBackingInt(@intCast(r.uintLessThan(u2, 3)));
            const favor: delta.text.Favor = @fromBackingInt(@intCast(r.uintLessThan(u3, 4)));
            var m = try delta.text.merge(edge, t[0], t[1], t[2], .{ .style = style, .favor = favor, .marker_size = r.uintAtMost(u16, 9), .seed = r.int(u64) });
            defer m.deinit(edge);
            if (favor != .none and m.conflicts > 0) @panic("a conflict that was decided");
            if (m.conflicts == 0 and m.text.len > t[0].len + t[1].len + t[2].len + 4) @panic("more than all three");
        }
        // And any two pieces of the files, both ways.
        if (rounds % 16 == 2) {
            const p = old[r.uintAtMost(usize, old.len)..];
            const q = new[r.uintAtMost(usize, new.len)..];
            const po = try edge.dupe(u8, p[0..@min(p.len, r.uintAtMost(usize, 3000))]);
            defer edge.free(po);
            const qn = try edge.dupe(u8, q[0..@min(q.len, r.uintAtMost(usize, 3000))]);
            defer edge.free(qn);
            const d = try delta.diff(edge, po, qn, .{ .level = 1, .window_log = 12 });
            defer edge.free(d);
            const z = try apply(edge, po, d, qn, r);
            if (z.failure != null or !z.right or z.size != qn.len) @panic("the way back is wrong");
        }
    }
    std.debug.print("{d} rounds, {d} accepted, all of them right\n", .{ rounds, accepted });
    for (reasons.keys(), reasons.values()) |k, v| std.debug.print("  {d:>9} {s}\n", .{ v, k });
}
