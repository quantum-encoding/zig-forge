//! Pictures taken apart, put together otherwise and damaged, decoded here and by libpng,
//! libjpeg-turbo, libwebp and giflib. What came of it is counted by format, what this library says,
//! what the partner says, and whether the pixels are the same; AUDIT.md explains each kind.
//!
//! usage: partners SECONDS SEED DIR...          one thread for each CPU
//!        partners --case SEED NUMBER DIR...    one case again; its file goes to case.bin

const std = @import("std");
const zi = @import("zig_image");
const Allocator = std.mem.Allocator;

const pixels_max = 1 << 20;
const limits: zi.Limits = .{ .max_pixels = pixels_max, .max_memory = 1 << 28 };

const c = struct {
    const Png = extern struct {
        @"opaque": ?*anyopaque = null,
        version: u32 = 1,
        width: u32 = 0,
        height: u32 = 0,
        format: u32 = 0,
        flags: u32 = 0,
        colormap_entries: u32 = 0,
        warning_or_error: u32 = 0,
        message: [64]u8 = @splat(0),
    };
    extern "c" fn png_image_begin_read_from_memory(*Png, [*]const u8, usize) c_int;
    extern "c" fn png_image_finish_read(*Png, ?*const anyopaque, [*]u8, i32, ?*anyopaque) c_int;
    extern "c" fn png_image_free(*Png) void;

    extern "c" fn tjInitDecompress() ?*anyopaque;
    extern "c" fn tjDecompressHeader3(?*anyopaque, [*]const u8, c_ulong, *c_int, *c_int, *c_int, *c_int) c_int;
    extern "c" fn tjDecompress2(?*anyopaque, [*]const u8, c_ulong, [*]u8, c_int, c_int, c_int, c_int, c_int) c_int;
    extern "c" fn tjGetErrorCode(?*anyopaque) c_int;
    extern "c" fn tjGetErrorStr2(?*anyopaque) [*:0]const u8;
    extern "c" fn tjDestroy(?*anyopaque) c_int;

    extern "c" fn WebPGetInfo([*]const u8, usize, *c_int, *c_int) c_int;
    extern "c" fn WebPDecodeRGBAInto([*]const u8, usize, [*]u8, usize, c_int) ?[*]u8;

    const Colors = extern struct { count: c_int, bits: c_int, sorted: bool, colors: ?[*][3]u8 };
    const Desc = extern struct { left: c_int, top: c_int, width: c_int, height: c_int, interlace: bool, colors: ?*Colors };
    const Saved = extern struct { desc: Desc, raster: ?[*]u8, extensions: c_int, extension: ?*anyopaque };
    const Gif = extern struct {
        width: c_int,
        height: c_int,
        resolution: c_int,
        background: c_int,
        aspect: u8,
        colors: ?*Colors,
        count: c_int,
        image: Desc,
        saved: ?[*]Saved,
        extensions: c_int,
        extension: ?*anyopaque,
        err: c_int,
        user: ?*anyopaque,
        private: ?*anyopaque,
    };
    const Control = extern struct { disposal: c_int, user: bool, delay: c_int, transparent: c_int };
    extern "c" fn DGifOpen(?*anyopaque, *const fn (*Gif, [*]u8, c_int) callconv(.c) c_int, *c_int) ?*Gif;
    extern "c" fn DGifSlurp(*Gif) c_int;
    extern "c" fn DGifCloseFile(*Gif, *c_int) c_int;
    extern "c" fn DGifSavedExtensionToGCB(*Gif, c_int, *Control) c_int;
    extern "c" fn GifErrorString(c_int) ?[*:0]const u8;
};

const Result = struct {
    /// Null for a picture without complaint.
    why: ?[]const u8 = null,
    w: u32 = 0,
    h: u32 = 0,
    /// Also of a damaged file, if the partner gives any.
    pixels: ?[]u8 = null,
};

fn libpng(a: Allocator, d: []const u8) !Result {
    var i: c.Png = .{};
    defer c.png_image_free(&i);
    if (c.png_image_begin_read_from_memory(&i, d.ptr, d.len) == 0) return .{ .why = try message(a, &i) };
    if (@as(u64, i.width) * i.height > pixels_max) return .{ .why = "large" };
    i.format = 3;
    const p = try a.alloc(u8, @as(usize, i.width) * i.height * 4);
    const w, const h = .{ i.width, i.height };
    if (c.png_image_finish_read(&i, null, p.ptr, 0, null) == 0) return .{ .why = try message(a, &i) };
    return .{ .w = w, .h = h, .pixels = p, .why = if (i.warning_or_error != 0) try message(a, &i) else null };
}

fn message(a: Allocator, i: *const c.Png) ![]const u8 {
    return a.dupe(u8, std.mem.sliceTo(&i.message, 0));
}

fn turbo(a: Allocator, d: []const u8) !Result {
    const h = c.tjInitDecompress() orelse return error.OutOfMemory;
    defer _ = c.tjDestroy(h);
    var v: [4]c_int = @splat(0);
    if (c.tjDecompressHeader3(h, d.ptr, d.len, &v[0], &v[1], &v[2], &v[3]) != 0 and c.tjGetErrorCode(h) != 0) return .{ .why = try a.dupe(u8, std.mem.span(c.tjGetErrorStr2(h))) };
    if (v[0] <= 0 or v[1] <= 0) return .{ .why = "no size" };
    const w: usize = @intCast(v[0]);
    const n: usize = @intCast(v[1]);
    if (w * n > pixels_max) return .{ .why = "large" };
    const p = try a.alloc(u8, w * n * 4);
    @memset(p, 0);
    const TJFLAG_ACCURATEDCT = 4096;
    if (c.tjDecompress2(h, d.ptr, d.len, p.ptr, v[0], 0, v[1], 7, TJFLAG_ACCURATEDCT) != 0) {
        const why = try a.dupe(u8, std.mem.span(c.tjGetErrorStr2(h)));
        if (c.tjGetErrorCode(h) != 0) return .{ .why = why };
        return .{ .w = @intCast(w), .h = @intCast(n), .pixels = p, .why = why };
    }
    return .{ .w = @intCast(w), .h = @intCast(n), .pixels = p };
}

fn webp(a: Allocator, d: []const u8) !Result {
    var w: c_int = 0;
    var h: c_int = 0;
    if (c.WebPGetInfo(d.ptr, d.len, &w, &h) == 0) return .{ .why = "header" };
    const n = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    if (n > pixels_max) return .{ .why = "large" };
    const p = try a.alloc(u8, n * 4);
    if (c.WebPDecodeRGBAInto(d.ptr, d.len, p.ptr, p.len, w * 4) == null) return .{ .why = "data" };
    return .{ .w = @intCast(w), .h = @intCast(h), .pixels = p };
}

const Feed = struct {
    d: []const u8,
    fn read(g: *c.Gif, to: [*]u8, n: c_int) callconv(.c) c_int {
        const f: *Feed = @ptrCast(@alignCast(g.user.?));
        const k = @min(f.d.len, @as(usize, @intCast(n)));
        @memcpy(to[0..k], f.d[0..k]);
        f.d = f.d[k..];
        return @intCast(k);
    }
};

/// The first frame on an empty canvas.
fn giflib(a: Allocator, d: []const u8) !Result {
    var f: Feed = .{ .d = d };
    var e: c_int = 0;
    const g = c.DGifOpen(&f, Feed.read, &e) orelse return .{ .why = "header" };
    defer _ = c.DGifCloseFile(g, &e);
    if (@as(u64, @intCast(g.width)) * @as(u64, @intCast(g.height)) > pixels_max) return .{ .why = "large" };
    var r: Result = .{};
    if (c.DGifSlurp(g) == 0) r.why = if (c.GifErrorString(g.err)) |s| std.mem.span(s) else "unknown";
    if (g.count < 1 or g.saved == null) return .{ .why = r.why orelse "no picture" };
    const s = &g.saved.?[0];
    const colors = s.desc.colors orelse g.colors orelse return .{ .why = "no colours" };
    const raster = s.raster orelse return .{ .why = r.why orelse "no raster" };
    // Of a cut picture giflib leaves the rest as malloc gave it.
    if (r.why != null and g.count == 1) return r;
    var control: c.Control = .{ .disposal = 0, .user = false, .delay = 0, .transparent = -1 };
    _ = c.DGifSavedExtensionToGCB(g, 0, &control);
    r.w = @intCast(g.width);
    r.h = @intCast(g.height);
    const p = try a.alloc(u8, @as(usize, r.w) * r.h * 4);
    @memset(p, 0);
    for (0..@intCast(s.desc.height)) |y| for (0..@intCast(s.desc.width)) |x| {
        const v = raster[y * @as(usize, @intCast(s.desc.width)) + x];
        const px = x + @as(usize, @intCast(s.desc.left));
        const py = y + @as(usize, @intCast(s.desc.top));
        if (px >= r.w or py >= r.h or v == control.transparent) continue;
        p[(py * r.w + px) * 4 ..][0..4].* = if (v < colors.count) colors.colors.?[v] ++ [1]u8{255} else .{ 0, 0, 0, 255 };
    };
    r.pixels = p;
    return r;
}

/// The parts a file consists of: chunks, segments or blocks. The first is the signature.
fn split(a: Allocator, kind: zi.Format, d: []const u8) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = switch (kind) {
        .png => 8,
        .jpeg => 2,
        .gif => 13 + if (d.len > 10 and d[10] & 0x80 != 0) @as(usize, 6) << @intCast(d[10] & 7) else 0,
        else => 12,
    };
    at = @min(at, d.len);
    try out.append(a, d[0..at]);
    while (at < d.len) {
        const rest = d[at..];
        var n: usize = rest.len;
        switch (kind) {
            .png => if (rest.len >= 12) {
                n = 12 + @as(usize, std.mem.readInt(u32, rest[0..4], .big));
            },
            .jpeg => if (rest.len >= 4) {
                const m = rest[1];
                n = if (m == 0xd9 or m == 0xd8) 2 else 2 + @as(usize, std.mem.readInt(u16, rest[2..4], .big));
                if (m == 0xda) while (n + 1 < rest.len and !(rest[n] == 0xff and rest[n + 1] != 0 and rest[n + 1] & 0xf8 != 0xd0)) {
                    n += 1;
                };
            },
            .gif => {
                n = switch (rest[0]) {
                    0x21 => 2,
                    0x2c => if (rest.len < 10) rest.len else 11 + if (rest[9] & 0x80 != 0) @as(usize, 6) << @intCast(rest[9] & 7) else 0,
                    else => 1,
                };
                if (n > 1) while (n < rest.len) {
                    const k = rest[n];
                    n += 1 + @as(usize, k);
                    if (k == 0) break;
                };
            },
            else => if (rest.len >= 8) {
                const k: usize = std.mem.readInt(u32, rest[4..8], .little);
                n = 8 + k + (k & 1);
            },
        }
        n = @min(n, rest.len);
        try out.append(a, rest[0..n]);
        at += n;
    }
    return out;
}

fn make(a: Allocator, r: std.Random, kind: zi.Format, d: []const u8, other: []const u8) ![]u8 {
    var parts = try split(a, kind, d);
    if (r.uintLessThan(u8, 3) > 0) for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
        const n = parts.items.len;
        if (n < 2) break;
        // The signature stays, as without it there is nothing to compare.
        const i = r.intRangeLessThan(usize, 1, n);
        switch (r.uintLessThan(u8, 5)) {
            0 => _ = parts.orderedRemove(i),
            1 => try parts.insert(a, r.intRangeAtMost(usize, 1, n), parts.items[i]),
            2 => std.mem.swap([]const u8, &parts.items[i], &parts.items[r.intRangeLessThan(usize, 1, n)]),
            else => {
                const from = try split(a, kind, other);
                if (from.items.len < 2) continue;
                const x = from.items[r.intRangeLessThan(usize, 1, from.items.len)];
                if (r.boolean()) parts.items[i] = x else try parts.insert(a, i, x);
            },
        }
    };
    const out = try std.mem.concat(a, u8, parts.items);
    if (r.uintLessThan(u8, 4) > 0 and out.len > 0) for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
        const at = r.uintLessThan(usize, if (r.boolean()) @min(out.len, 120) else out.len);
        switch (r.uintLessThan(u8, 4)) {
            0, 1 => out[at] ^= @as(u8, 1) << r.int(u3),
            2 => out[at] = r.int(u8),
            else => out[at] +%= if (r.boolean()) 1 else 255,
        }
    };
    if (kind == .webp and out.len >= 8 and r.uintLessThan(u8, 8) > 0) std.mem.writeInt(u32, out[4..8], @intCast(out.len - 8), .little);
    if (kind == .png and r.uintLessThan(u8, 8) > 0) {
        var at: usize = 8;
        while (at + 12 <= out.len) {
            const n = std.mem.readInt(u32, out[at..][0..4], .big);
            if (n > out.len - at - 12) break;
            std.mem.writeInt(u32, out[at + 8 + n ..][0..4], std.hash.Crc32.hash(out[at + 4 ..][0 .. n + 4]), .big);
            at += 12 + n;
        }
    }
    return if (r.uintLessThan(u8, 20) == 0) out[0..r.uintAtMost(usize, out.len)] else out;
}

/// libpng converts to sRGB, which is not done here with `to_srgb` off.
fn withoutColour(a: Allocator, d: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const parts = try split(a, .png, d);
    for (parts.items) |p| {
        const skip = p.len >= 12 and for ([_]*const [4]u8{ "gAMA", "cHRM", "sRGB", "iCCP", "sBIT" }) |k| {
            if (std.mem.eql(u8, p[4..8], k)) break true;
        } else false;
        if (!skip) try out.appendSlice(a, p);
    }
    return out.items;
}

/// The colour of what cannot be seen does not count.
fn differ(x: []const u8, y: []const u8) ?usize {
    var i: usize = 0;
    while (i < x.len) : (i += 4) {
        if (x[i + 3] == 0 and y[i + 3] == 0) continue;
        if (!std.mem.eql(u8, x[i..][0..4], y[i..][0..4])) return i / 4;
    }
    return null;
}

const Tally = std.StringArrayHashMapUnmanaged(struct { n: u64, first: u64 });

/// Returns what the case is counted as.
fn case(a: Allocator, seed: u64, n: u64, corpus: []const []const u8, tell: ?std.Io) ![]const u8 {
    var random = std.Random.DefaultPrng.init(seed ^ n *% 0x9e3779b97f4a7c15);
    const r = random.random();
    const from = corpus[r.uintLessThan(usize, corpus.len)];
    const kind = zi.detect(from).?;
    var other = r.uintLessThan(usize, corpus.len);
    while (zi.detect(corpus[other]).? != kind) other = (other + 1) % corpus.len;
    const d = try make(a, r, kind, from, corpus[other]);
    if (tell) |io| try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "case.bin", .data = d });
    if (zi.detect(d) != kind) return "no longer that format";
    const x = try switch (kind) {
        .png => libpng(a, try withoutColour(a, d)),
        .jpeg => turbo(a, d),
        .gif => giflib(a, d),
        else => webp(a, d),
    };
    var here: []const u8 = "ok";
    var same: []const u8 = "";
    if (zi.decode(a, d, .{ .limits = limits, .orient = false, .to_srgb = false })) |i| {
        if (x.pixels) |p| {
            same = if (i.width != x.w or i.height != x.h) ", other size" else if (differ(i.pixels, p)) |at| blk: {
                if (tell != null) std.debug.print("{d}x{d}, at {d},{d}: here {any}, partner {any}\n", .{ i.width, i.height, at % i.width, at / i.width, i.pixels[at * 4 ..][0..4], p[at * 4 ..][0..4] });
                break :blk ", other pixels";
            } else ", the same";
        }
    } else |e| here = @errorName(e);
    // libwebp's simple interface does not take these.
    const moving = kind == .webp and std.mem.indexOf(u8, d, "ANIM") != null;
    // libpng rounds these otherwise.
    const deep = kind == .png and d.len > 24 and d[24] == 16;
    return std.fmt.allocPrint(a, "{t}{s}{s}: here {s}, partner {s}{s}", .{ kind, if (moving) " animated" else "", if (deep) " of 16 bits" else "", here, x.why orelse "ok", same });
}

const Shared = struct { io: std.Io, end: i96, seed: u64, corpus: []const []const u8, next: std.atomic.Value(u64) = .init(0) };

fn work(s: *Shared, t: *Tally) void {
    const gpa = std.heap.c_allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    while (std.Io.Timestamp.now(s.io, .awake).nanoseconds < s.end) for (0..20) |_| {
        const n = s.next.fetchAdd(1, .monotonic);
        const k = case(arena.allocator(), s.seed, n, s.corpus, null) catch |e| std.debug.panic("--case {d} {d}: {t}", .{ s.seed, n, e });
        const g = t.getOrPut(gpa, k) catch @panic("memory");
        if (!g.found_existing) {
            g.key_ptr.* = gpa.dupe(u8, k) catch @panic("memory");
            g.value_ptr.* = .{ .n = 0, .first = n };
        }
        g.value_ptr.n += 1;
        _ = arena.reset(.retain_capacity);
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) return error.Usage;
    const one = std.mem.eql(u8, args[1], "--case");
    var corpus: std.ArrayList([]const u8) = .empty;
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
            const kind = zi.detect(d) orelse continue;
            if (kind != .avif) try corpus.append(a, d);
        }
    }
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    if (one) {
        std.debug.print("{s}\n", .{try case(std.heap.c_allocator, seed, try std.fmt.parseInt(u64, args[3], 10), corpus.items, io)});
        return;
    }
    var s: Shared = .{ .io = io, .seed = seed, .corpus = corpus.items, .end = std.Io.Timestamp.now(io, .awake).nanoseconds + try std.fmt.parseInt(i96, args[1], 10) * std.time.ns_per_s };
    const threads = try a.alloc(std.Thread, std.Thread.getCpuCount() catch 1);
    const tallies = try a.alloc(Tally, threads.len);
    @memset(tallies, .empty);
    for (threads, tallies) |*t, *y| t.* = try std.Thread.spawn(.{}, work, .{ &s, y });
    for (threads) |t| t.join();
    var all: Tally = .empty;
    for (tallies) |t| for (t.keys(), t.values()) |k, v| {
        const g = try all.getOrPut(a, k);
        if (!g.found_existing) g.value_ptr.* = v else {
            g.value_ptr.n += v.n;
            g.value_ptr.first = @min(g.value_ptr.first, v.first);
        }
    };
    for (all.keys(), all.values()) |k, v| std.debug.print("{d:>9} {s} (case {d})\n", .{ v.n, k, v.first });
}
