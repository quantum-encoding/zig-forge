//! Fuzzing: damaged copies of real files through every decoder, and random pictures through the
//! encoders and back. An error is a fine answer; a crash, a leak, a hang or a wrong pixel is not.
//! Always built ReleaseSafe, so that every overflow, bounds and unreachable check is live.
//!
//! usage: fuzz SECONDS SEED DIR...          one thread for each CPU
//!        fuzz --case SEED NUMBER DIR...    one case again
//!
//! Every case is a pure function of the seed, its number and the files.

const std = @import("std");
const zi = @import("zig_image");
const Allocator = std.mem.Allocator;

const limits: zi.Limits = .{ .max_pixels = 1 << 17, .max_animation_pixels = 1 << 19, .max_frames = 64, .max_memory = 1 << 25 };

const Shared = struct {
    io: std.Io,
    seed: u64,
    corpus: []const []const u8,
    profiles: []const []const u8,
    next: std.atomic.Value(u64) = .init(0),
    whole: std.atomic.Value(u64) = .init(0),
    refused: std.atomic.Value(u64) = .init(0),
    slowest: std.atomic.Value(u64) = .init(0),
    slowest_case: std.atomic.Value(u64) = .init(0),
    end: std.Io.Timestamp,
};

fn mutate(r: std.Random, buf: []u8, corpus: []const []const u8) []u8 {
    var out = buf;
    if (out.len == 0) return out;
    for (0..@as(usize, 1) << r.uintAtMost(u3, 4)) |_| {
        // Headers sit near the front; aim there half of the time.
        const at = r.uintLessThan(usize, if (r.boolean()) @min(out.len, 200) else out.len);
        switch (r.uintLessThan(u8, 9)) {
            0, 1, 2 => out[at] ^= @as(u8, 1) << r.int(u3),
            3, 4 => out[at] = r.int(u8),
            5 => out[at] = if (r.boolean()) 0xff else 0,
            6 => {
                const from = corpus[r.uintLessThan(usize, corpus.len)];
                if (from.len == 0) continue;
                const p = r.uintLessThan(usize, from.len);
                const n = @min(r.uintAtMost(usize, 64), from.len - p, out.len - at);
                @memcpy(out[at..][0..n], from[p..][0..n]);
            },
            7 => {
                const n = r.uintLessThan(usize, out.len - at) / 4;
                std.mem.copyForwards(u8, out[at .. out.len - n], out[at + n ..]);
                out = out[0 .. out.len - n];
            },
            else => if (r.uintLessThan(u8, 4) == 0) {
                out = out[0 .. at + 1];
            },
        }
        if (out.len == 0) return out;
    }
    return out;
}

/// Checksums made right again, so that damage gets past them.
fn mendPng(d: []u8) void {
    var at: usize = 8;
    while (at + 12 <= d.len) {
        const n = std.mem.readInt(u32, d[at..][0..4], .big);
        if (n > d.len - at - 12) return;
        std.mem.writeInt(u32, d[at + 8 + n ..][0..4], std.hash.Crc32.hash(d[at + 4 ..][0 .. n + 4]), .big);
        at += 12 + n;
    }
}

fn case(gpa: Allocator, seed: u64, n: u64, corpus: []const []const u8, profiles: []const []const u8) !bool {
    var random = std.Random.DefaultPrng.init(seed ^ n *% 0x9e3779b97f4a7c15);
    const r = random.random();
    if (n % 16 == 0) return roundTrip(gpa, r);
    // A PNG's are behind a checksum, where damage seldom gets.
    if (n % 16 == 1 and profiles.len > 0) return profile(gpa, r, profiles);
    const from = corpus[r.uintLessThan(usize, corpus.len)];
    const copy = try gpa.dupe(u8, from);
    defer gpa.free(copy);
    const d = mutate(r, copy, corpus);
    if (zi.detect(d) == .png and r.uintLessThan(u8, 8) > 0) mendPng(d);
    const o: zi.Options = .{ .limits = limits, .damage = if (r.boolean()) .keep else .refuse, .orient = r.boolean(), .to_srgb = r.boolean() };
    var ok = false;
    if (zi.info(gpa, d, o)) |_| {} else |_| {}
    if (zi.decode(gpa, d, o)) |i_| {
        var i = i_;
        defer i.deinit(gpa);
        if (i.pixels.len != @as(usize, i.width) * i.height * 4) return error.WrongSize;
        ok = true;
    } else |_| {}
    const a = zi.Animation.open(gpa, d, o) catch return ok;
    defer a.close();
    while (a.next() catch return ok) |f| if (f.pixels.len != @as(usize, a.width) * a.height * 4) return error.WrongSize;
    return ok;
}

fn profile(gpa: Allocator, r: std.Random, profiles: []const []const u8) !bool {
    const copy = try gpa.dupe(u8, profiles[r.uintLessThan(usize, profiles.len)]);
    defer gpa.free(copy);
    const t = (zi.icc.Transform.init(gpa, mutate(r, copy, profiles), r.enumValue(zi.Space)) catch return false) orelse return true;
    defer t.deinit(gpa);
    var p: [4096]u8 = undefined;
    r.bytes(&p);
    t.run(&p, &p);
    return true;
}

fn roundTrip(gpa: Allocator, r: std.Random) !bool {
    var i = try zi.Image.init(gpa, r.intRangeAtMost(u32, 1, 200), r.intRangeAtMost(u32, 1, 60));
    defer i.deinit(gpa);
    const p = std.mem.bytesAsSlice(u32, i.pixels);
    const mask = r.int(u32) | r.int(u32);
    const colors = r.intRangeAtMost(u32, 1, 600);
    const kind = r.uintLessThan(u8, 4);
    for (p, 0..) |*v, k| v.* = switch (kind) {
        0 => r.int(u32) & mask,
        1 => r.uintLessThan(u32, colors) *% 0x9e3779b1 & mask,
        2 => if (k > 0 and r.uintLessThan(u8, 20) > 0) p[k - 1 - r.uintLessThan(usize, @min(k, 300))] else r.int(u32),
        else => @as(u32, @intCast((k % i.width * 3 + k / i.width * 2) & 0xff)) *% 0x01010101 | 0xff000000,
    };
    inline for (.{ zi.encode.png, zi.encode.webp }) |encode| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try encode(gpa, &out.writer, i, .{});
        var back = try zi.decode(gpa, out.written(), .{});
        defer back.deinit(gpa);
        if (back.width != i.width or !std.mem.eql(u8, back.pixels, i.pixels)) return error.WrongPixels;
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try zi.encode.jpeg(gpa, &out.writer, i, .{ .quality = r.uintAtMost(u8, 100), .optimize = r.boolean(), .gray = r.boolean(), .subsampling = r.enumValue(zi.encode.Subsampling) });
    var back = try zi.decode(gpa, out.written(), .{});
    back.deinit(gpa);
    return true;
}

fn work(s: *Shared) void {
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    const gpa = debug.allocator();
    while (true) {
        const n = s.next.fetchAdd(1, .monotonic);
        const from = std.Io.Clock.awake.now(s.io);
        if (from.nanoseconds >= s.end.nanoseconds) break;
        const ok = case(gpa, s.seed, n, s.corpus, s.profiles) catch |e| std.debug.panic("case {d} {d}: {t}", .{ s.seed, n, e });
        _ = (if (ok) &s.whole else &s.refused).fetchAdd(1, .monotonic);
        const took: u64 = @intCast(from.untilNow(s.io, .awake).nanoseconds);
        if (took > s.slowest.fetchMax(took, .monotonic)) s.slowest_case.store(n, .monotonic);
        if (n % 1024 == 0 and debug.detectLeaks() != 0) std.debug.panic("leak by case {d} {d} at the latest", .{ s.seed, n });
    }
    if (debug.deinit() == .leak) std.debug.panic("leak", .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) return error.Usage;
    const one = std.mem.eql(u8, args[1], "--case");
    var corpus: std.ArrayList([]const u8) = .empty;
    var profiles: std.ArrayList([]const u8) = .empty;
    for (args[if (one) 4 else 3..]) |path| {
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.kind == .file) try names.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn before(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.before);
        for (names.items) |name| {
            const d = try dir.readFileAlloc(io, name, a, .limited(1 << 22));
            if (zi.detect(d) != null) try corpus.append(a, d) else if (std.mem.endsWith(u8, name, ".icc")) try profiles.append(a, d);
        }
    }
    if (one) {
        std.debug.print("{}\n", .{try case(init.gpa, try std.fmt.parseInt(u64, args[2], 10), try std.fmt.parseInt(u64, args[3], 10), corpus.items, profiles.items)});
        return;
    }
    const now = std.Io.Clock.awake.now(io);
    var s: Shared = .{ .io = io, .seed = try std.fmt.parseInt(u64, args[2], 10), .corpus = corpus.items, .profiles = profiles.items, .end = .{ .nanoseconds = now.nanoseconds + try std.fmt.parseInt(i96, args[1], 10) * std.time.ns_per_s } };
    const threads = try a.alloc(std.Thread, std.Thread.getCpuCount() catch 1);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&s});
    for (threads) |t| t.join();
    std.debug.print("{d} files, {d} profiles, {d} cases: {d} decoded, {d} refused; slowest {d} ms, case {d}\n", .{ corpus.items.len, profiles.items.len, s.whole.load(.monotonic) + s.refused.load(.monotonic), s.whole.load(.monotonic), s.refused.load(.monotonic), s.slowest.load(.monotonic) / std.time.ns_per_ms, s.slowest_case.load(.monotonic) });
}
