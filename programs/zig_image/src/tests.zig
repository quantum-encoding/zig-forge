//! The reference decoders' answers for the files in testdata/ (tools/make_testdata.py), damaged
//! input, and limits.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const zi = @import("root.zig");
const types = @import("types.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

fn read(name: []const u8) ![]u8 {
    var room: [256]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&room, "testdata/{s}", .{name}), testing.allocator, .limited(1 << 24));
}

fn hex(d: []const u8) [64]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(d, &h, .{});
    return std.fmt.bytesToHex(h, .lower);
}

/// As the manifest has it: colour under alpha 0 does not count.
fn pixelHash(p: []const u8) ![32]u8 {
    const c = try testing.allocator.dupe(u8, p);
    defer testing.allocator.free(c);
    var i: usize = 0;
    while (i < c.len) : (i += 4) if (c[i + 3] == 0) {
        c[i..][0..4].* = @splat(0);
    };
    return hex(c)[0..32].*;
}

const Entry = struct {
    name: []const u8,
    sha256: []const u8,
    by: []const u8,
    /// "refused", or the size, and then each frame.
    size: []const u8,
    frames: std.mem.TokenIterator(u8, .scalar),

    fn kind(e: Entry) []const u8 {
        return e.name[0..std.mem.indexOfScalar(u8, e.name, '/').?];
    }

    fn options(e: Entry) zi.Options {
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        return .{ .to_srgb = false, .orient = is(e.kind(), "avif") or is(e.kind(), "orientation") };
    }
};

const Manifest = struct {
    text: []u8,
    lines: std.mem.TokenIterator(u8, .scalar),

    fn open() !Manifest {
        const t = try read("manifest.txt");
        return .{ .text = t, .lines = std.mem.tokenizeScalar(u8, t, '\n') };
    }
    fn next(m: *Manifest) ?Entry {
        var w = std.mem.tokenizeScalar(u8, m.lines.next() orelse return null, ' ');
        return .{ .name = w.next().?, .sha256 = w.next().?, .by = w.next().?, .size = w.next().?, .frames = w };
    }
};

fn checkEntry(e_: Entry, d: []const u8) !void {
    var e = e_;
    try testing.expectEqualStrings(e.sha256, &hex(d));
    const refused = std.mem.eql(u8, e.size, "refused");
    if (std.mem.eql(u8, e.kind(), "pngsuite")) {
        var i = zi.decode(testing.allocator, d, e.options()) catch |x| return if (refused) {} else x;
        defer i.deinit(testing.allocator);
        try testing.expect(!refused);
        const want = e.frames.next().?;
        try testing.expectEqualStrings(want[want.len - 32 ..], &try pixelHash(i.pixels));
        return;
    }
    const a = zi.Animation.open(testing.allocator, d, e.options()) catch |x| return if (refused) {} else x;
    defer a.close();
    var room: [32]u8 = undefined;
    const distinct = std.mem.endsWith(u8, e.by, "-distinct");
    var last: ?[32]u8 = null;
    while (a.next() catch |x| return if (refused) {} else x) |f| {
        if (refused) continue;
        try testing.expectEqualStrings(e.size, try std.fmt.bufPrint(&room, "{d}x{d}", .{ a.width, a.height }));
        const h = try pixelHash(f.pixels);
        // gif2webp joins frames that look the same.
        if (distinct and last != null and std.mem.eql(u8, &last.?, &h)) continue;
        last = h;
        const want = e.frames.next() orelse return error.MoreFrames;
        const colon = std.mem.indexOfScalar(u8, want, ':').?;
        try testing.expectEqualStrings(want[colon + 1 ..], &h);
        if (want[0] != '-') try testing.expectApproxEqAbs(try std.fmt.parseFloat(f64, want[0..colon]), @as(f64, @floatFromInt(f.delay_ms)), 1);
    }
    try testing.expect(!refused);
    try testing.expectEqual(null, e.frames.next());
}

fn anchors(kind: []const u8, least: usize) !void {
    var m = try Manifest.open();
    defer testing.allocator.free(m.text);
    var n: usize = 0;
    while (m.next()) |e| {
        if (!std.mem.eql(u8, e.kind(), kind)) continue;
        const d = try read(e.name);
        defer testing.allocator.free(d);
        checkEntry(e, d) catch |x| {
            std.debug.print("{s}\n", .{e.name});
            return x;
        };
        n += 1;
    }
    try testing.expect(n >= least);
}

test "anchor: PngSuite as libpng decodes it" {
    try anchors("pngsuite", 170);
}
test "anchor: APNG as Pillow or ffmpeg shows it" {
    try anchors("apng", 45);
}
test "anchor: JPEG as djpeg decodes it" {
    try anchors("jpeg", 60);
}
test "anchor: GIF as Pillow or libwebp shows it" {
    try anchors("gif", 35);
}
test "anchor: WebP as dwebp and anim_dump decode it" {
    try anchors("webp", 70);
}
test "anchor: AVIF as avifdec decodes it" {
    try anchors("avif", 60);
}
test "anchor: EXIF orientation as Pillow turns it" {
    try anchors("orientation", 24);
}

test "anchor: ICC profiles as Little CMS converts them" {
    const names = [_][]const u8{ "AdobeCompat-v2", "AdobeCompat-v4", "DisplayP3-v4", "DisplayP3-v2-magic", "ProPhoto-v4", "Rec2020-v2-micro", "sGrey-v2-micro", "sGrey-v4", "CGATS001Compat-v2-micro", "sRGB-v4", "sRGB-v2-nano" };
    const count = 4096;
    for (names) |name| {
        var room: [64]u8 = undefined;
        const profile = try read(try std.fmt.bufPrint(&room, "icc/{s}.icc", .{name}));
        defer testing.allocator.free(profile);
        const want = try read(try std.fmt.bufPrint(&room, "icc/{s}.rgb", .{name}));
        defer testing.allocator.free(want);
        const n: usize = if (std.mem.eql(u8, profile[16..20], "CMYK")) 4 else if (std.mem.eql(u8, profile[16..20], "GRAY")) 1 else 3;
        const p = try testing.allocator.alloc(u8, count * 4);
        defer testing.allocator.free(p);
        for (0..count) |i| {
            var c: [4]u8 = .{ 0, 0, 0, 255 };
            for (c[0..n], 0..) |*v, j| {
                const k = i * n + j;
                v.* = @truncate(k * 151 + k / 256 * 7);
            }
            if (n == 1) c = .{ c[0], c[0], c[0], 255 };
            p[i * 4 ..][0..4].* = c;
        }
        if (try zi.icc.Transform.init(testing.allocator, profile, if (n == 4) .cmyk else if (n == 1) .gray else .rgb)) |t| {
            defer t.deinit(testing.allocator);
            t.run(p, p);
        } else try testing.expect(std.mem.startsWith(u8, name, "sRGB") or std.mem.startsWith(u8, name, "sGrey"));
        for (0..count) |i| for (0..3) |c| {
            if (@abs(@as(i32, p[i * 4 + c]) - want[i * 3 + c]) > 1) {
                std.debug.print("{s}: colour {d}\n", .{ name, i });
                return error.TooFarOff;
            }
        };
    }
}

test "anchor: JPEG is cjpeg's to the byte; PNG and WebP are what Pillow and dwebp read back" {
    const list = try read("encoded.txt");
    defer testing.allocator.free(list);
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var w = std.mem.tokenizeScalar(u8, line, ' ');
        const d = try read(w.next().?);
        defer testing.allocator.free(d);
        var i = try zi.decode(testing.allocator, d, .{ .to_srgb = false, .orient = false });
        defer i.deinit(testing.allocator);
        const kind = w.next().?;
        const want = w.next().?;
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        if (std.mem.eql(u8, kind, "jpeg")) {
            var o: zi.encode.JpegOptions = .{};
            while (w.next()) |f| {
                if (std.mem.startsWith(u8, f, "--quality=")) o.quality = try std.fmt.parseInt(u8, f[10..], 10);
                if (std.mem.eql(u8, f, "--4:2:2")) o.subsampling = .@"4:2:2";
                if (std.mem.eql(u8, f, "--4:4:4")) o.subsampling = .@"4:4:4";
                if (std.mem.eql(u8, f, "--gray")) o.gray = true;
                if (std.mem.eql(u8, f, "--usual-tables")) o.optimize = false;
            }
            try zi.encode.jpeg(testing.allocator, &out.writer, i, o);
        } else {
            if (std.mem.eql(u8, kind, "png")) try zi.encode.png(testing.allocator, &out.writer, i, .{}) else try zi.encode.webp(testing.allocator, &out.writer, i, .{});
            var back = try zi.decode(testing.allocator, out.written(), .{});
            defer back.deinit(testing.allocator);
            try testing.expectEqualSlices(u8, i.pixels, back.pixels);
        }
        testing.expectEqualStrings(want, &hex(out.written())) catch |x| {
            std.debug.print("{s}\n", .{line});
            return x;
        };
    }
    try testing.expect(n >= 42);
}

test "encoders give back random pictures of every size and kind" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (0..300) |k| {
        const w = r.intRangeAtMost(u32, 1, if (k % 10 == 0) 300 else 40);
        const h = r.intRangeAtMost(u32, 1, 40);
        var i = try zi.Image.init(testing.allocator, w, h);
        defer i.deinit(testing.allocator);
        const mask: u32 = switch (k % 6) {
            0 => 0xffffffff,
            1 => 0x01010101,
            2 => 0x80c0e0f0,
            3 => 0x00ffffff,
            4 => 0x00000000,
            else => 0x00030303,
        };
        const run = r.intRangeAtMost(usize, 1, 9);
        var c: u32 = 0;
        for (0..w * h) |p| {
            if (p % run == 0) c = r.int(u32) & mask | (if (k % 6 == 3 or k % 6 == 5) @as(u32, 0xff000000) else 0);
            const gray = c & 0xff;
            std.mem.writeInt(u32, i.pixels[p * 4 ..][0..4], if (k % 5 == 0) (gray * 0x010101) | (c & 0xff000000) else c, .little);
        }
        inline for (.{ zi.encode.png, zi.encode.webp }) |encode| {
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try encode(testing.allocator, &out.writer, i, .{});
            var back = try zi.decode(testing.allocator, out.written(), .{});
            defer back.deinit(testing.allocator);
            try testing.expectEqual(w, back.width);
            try testing.expectEqualSlices(u8, i.pixels, back.pixels);
        }
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try zi.encode.jpeg(testing.allocator, &out.writer, i, .{ .quality = @intCast(k % 101), .optimize = k % 2 == 0, .gray = k % 7 == 0, .subsampling = @enumFromInt(k % 3) });
        var back = try zi.decode(testing.allocator, out.written(), .{});
        defer back.deinit(testing.allocator);
        try testing.expectEqual(h, back.height);
    }
}

/// Everything a caller can ask of a file. An error is a fine answer.
fn everything(gpa: Allocator, d: []const u8, limits: zi.Limits) !void {
    const own = struct {
        fn pass(e: anyerror) !void {
            if (e == error.OutOfMemory) return error.OutOfMemory;
        }
    };
    for ([2]zi.Damage{ .refuse, .keep }) |damage| {
        const o: zi.Options = .{ .limits = limits, .damage = damage };
        if (zi.info(gpa, d, o)) |_| {} else |e| try own.pass(e);
        if (zi.decode(gpa, d, o)) |i_| {
            var i = i_;
            try testing.expectEqual(@as(usize, i.width) * i.height * 4, i.pixels.len);
            i.deinit(gpa);
        } else |e| try own.pass(e);
        if (zi.Animation.open(gpa, d, o)) |a| {
            defer a.close();
            while (a.next() catch |e| blk: {
                try own.pass(e);
                break :blk null;
            }) |f| try testing.expectEqual(@as(usize, a.width) * a.height * 4, f.pixels.len);
        } else |e| try own.pass(e);
    }
}

const tight: zi.Limits = .{ .max_pixels = 1 << 18, .max_animation_pixels = 1 << 20, .max_memory = 1 << 25 };

test "damaged: every file cut short and with bytes changed" {
    var m = try Manifest.open();
    defer testing.allocator.free(m.text);
    var random = std.Random.DefaultPrng.init(1);
    const r = random.random();
    while (m.next()) |e| {
        const d = try read(e.name);
        defer testing.allocator.free(d);
        errdefer std.debug.print("{s}\n", .{e.name});
        for (0..3) |_| try everything(testing.allocator, d[0..r.uintAtMost(usize, d.len)], tight);
        for (0..5) |_| {
            const c = try testing.allocator.dupe(u8, d);
            defer testing.allocator.free(c);
            for (0..r.intRangeAtMost(usize, 1, 6)) |_| c[r.uintLessThan(usize, c.len)] = r.int(u8);
            try everything(testing.allocator, c, tight);
        }
    }
}

test "damaged: a file cut short is refused, or kept in part when asked" {
    for ([_][]const u8{ "pngsuite/basn6a16.png", "jpeg/gray.jpg", "webp/test.webp", "jpeg/rgb.jpg" }) |name| {
        const d = try read(name);
        defer testing.allocator.free(d);
        errdefer std.debug.print("{s}\n", .{name});
        const short = d[0 .. d.len * 2 / 3];
        try testing.expectError(error.Damaged, zi.decode(testing.allocator, short, .{}));
        var whole = try zi.decode(testing.allocator, d, .{});
        defer whole.deinit(testing.allocator);
        try testing.expect(whole.complete);
        var part = try zi.decode(testing.allocator, short, .{ .damage = .keep });
        defer part.deinit(testing.allocator);
        try testing.expect(!part.complete);
        // What is there is right.
        try testing.expectEqualSlices(u8, whole.row(0), part.row(0));
    }
}

/// Fail the first allocation, then the second, until none is left. (std's
/// checkAllAllocationFailures wants the same count in each run, which an arena that grows in
/// place does not give.)
fn failEach(f: anytype, args: anytype) !void {
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = k });
        if (@call(.auto, f, .{failing.allocator()} ++ args)) {
            try testing.expect(!failing.has_induced_failure);
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    // Fewer would mean that the file was turned away at once.
    errdefer std.debug.print("{d} allocations\n", .{k});
    try testing.expect(k >= 6);
}

test "damaged: a second frame header does not change what the first one said" {
    const d = try read("jpeg/rgb.jpg");
    defer testing.allocator.free(d);
    const at = std.mem.indexOf(u8, d, "\xff\xc0").?;
    const n = 2 + @as(usize, std.mem.readInt(u16, d[at + 2 ..][0..2], .big));
    // The same again before the end marker, as a progressive one.
    const c = try std.mem.concat(testing.allocator, u8, &.{ d[0 .. d.len - 2], "\xff\xc2", d[at + 2 .. at + n], d[d.len - 2 ..] });
    defer testing.allocator.free(c);
    try testing.expectError(error.Damaged, zi.decode(testing.allocator, c, .{}));
    var whole = try zi.decode(testing.allocator, d, .{});
    defer whole.deinit(testing.allocator);
    var i = try zi.decode(testing.allocator, c, .{ .damage = .keep });
    defer i.deinit(testing.allocator);
    try testing.expect(!i.complete);
    try testing.expectEqualSlices(u8, whole.pixels, i.pixels);
}

test "memory: every allocation can fail, and nothing leaks" {
    for ([_][]const u8{ "pngsuite/basi3p04.png", "orientation/6.png", "orientation/6.jpg", "orientation/6.webp", "avif/white_1x1.avif", "avif/circle_custom_properties.avif", "webp/small_31x13.webp", "webp/alpha_color_cache.webp" }) |name| {
        const d = try read(name);
        defer testing.allocator.free(d);
        errdefer std.debug.print("{s}\n", .{name});
        try failEach(everything, .{ d, zi.Limits{} });
    }
    var i = try zi.Image.init(testing.allocator, 20, 9);
    defer i.deinit(testing.allocator);
    for (i.pixels, 0..) |*p, k| p.* = @truncate(k *% k);
    const encode = struct {
        fn all(gpa: Allocator, image: zi.Image) !void {
            var none: [64]u8 = undefined;
            var w: std.Io.Writer.Discarding = .init(&none);
            try zi.encode.png(gpa, &w.writer, image, .{});
            try zi.encode.jpeg(gpa, &w.writer, image, .{});
            try zi.encode.webp(gpa, &w.writer, image, .{});
        }
    };
    try failEach(encode.all, .{i});
}

/// Refuses, and notes, any allocation as large as a picture that breaks the limits.
const Watch = struct {
    most: usize = 0,

    fn allocator(w: *Watch) Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(p));
        w.most = @max(w.most, n);
        return testing.allocator.rawAlloc(n, a, ra);
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, a, ra);
    }
};

test "limits: a size too large is refused before memory is taken for it" {
    var m = try Manifest.open();
    defer testing.allocator.free(m.text);
    var n: usize = 0;
    while (m.next()) |e| {
        if (std.mem.eql(u8, e.size, "refused")) continue;
        var sides = std.mem.splitScalar(u8, e.size, 'x');
        const w = try std.fmt.parseInt(u64, sides.next().?, 10);
        const h = try std.fmt.parseInt(u64, sides.next().?, 10);
        if (w * h < 4000) continue;
        const d = try read(e.name);
        defer testing.allocator.free(d);
        errdefer std.debug.print("{s}\n", .{e.name});
        for ([3]zi.Limits{ .{ .max_pixels = 1000 }, .{ .max_side = @intCast(@max(w, h) - 1) }, .{ .max_memory = 1 << 13 } }, 0..) |limits, k| {
            var watch: Watch = .{};
            // A cropped or turned AVIF is larger as stored.
            try testing.expectError(error.TooLarge, zi.decode(watch.allocator(), d, .{ .limits = limits }));
            // The tables of a decoder and a file's own bytes, but not pixels.
            if (k != 1) try testing.expect(watch.most < 1 << 17 or watch.most <= d.len);
        }
        n += 1;
    }
    try testing.expect(n > 60);
}

test "limits: frames of an animation" {
    const d = try read("gif/r90.gif");
    defer testing.allocator.free(d);
    // It has eight.
    try testing.expectError(error.TooLarge, zi.info(testing.allocator, d, .{ .limits = .{ .max_frames = 7 } }));
    for ([2]zi.Limits{ .{ .max_frames = 7 }, .{ .max_animation_pixels = 7 * 27 * 12 } }) |limits| {
        const a = try zi.Animation.open(testing.allocator, d, .{ .limits = limits });
        defer a.close();
        for (0..7) |_| try testing.expect(try a.next() != null);
        try testing.expectError(error.TooLarge, a.next());
    }
}

/// An AVIF file of 64 by 64 made of parts, as the encoders do not write what is tried here.
const Avif = struct {
    b: std.ArrayList(u8) = .empty,

    const gpa = testing.allocator;

    fn put(f: *Avif, comptime T: type, v: T) !void {
        try f.b.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(T, v)));
    }
    /// Gives the place of the length, for `end`.
    fn begin(f: *Avif, kind: *const [4]u8, full: bool) !usize {
        const at = f.b.items.len;
        try f.put(u32, 0);
        try f.b.appendSlice(gpa, kind);
        if (full) try f.put(u32, 0);
        return at;
    }
    fn end(f: *Avif, at: usize) void {
        std.mem.writeInt(u32, f.b.items[at..][0..4], @intCast(f.b.items.len - at), .big);
    }

    /// One picture, whose data is `data`. Its properties are listed `lists` times, and
    /// `references` name it as what they describe.
    fn make(data: []const u8, lists: u32, references: u16) ![]u8 {
        var f: Avif = .{};
        errdefer f.b.deinit(gpa);
        const ftyp = try f.begin("ftyp", false);
        try f.b.appendSlice(gpa, "avif\x00\x00\x00\x00avifmif1");
        f.end(ftyp);
        const meta = try f.begin("meta", true);
        const hdlr = try f.begin("hdlr", true);
        try f.b.appendSlice(gpa, "\x00\x00\x00\x00pict");
        try f.b.appendNTimes(gpa, 0, 13);
        f.end(hdlr);
        const pitm = try f.begin("pitm", true);
        try f.put(u16, 1);
        f.end(pitm);
        const iinf = try f.begin("iinf", true);
        try f.put(u16, 1);
        const infe = try f.begin("infe", true);
        f.b.items[infe + 8] = 2;
        try f.put(u16, 1);
        try f.put(u16, 0);
        try f.b.appendSlice(gpa, "av01\x00");
        f.end(infe);
        f.end(iinf);
        const iloc = try f.begin("iloc", true);
        try f.put(u16, 0x4400);
        try f.put(u16, 1);
        try f.put(u16, 1);
        try f.put(u16, 0);
        try f.put(u16, 1);
        const place = f.b.items.len;
        try f.put(u32, 0);
        try f.put(u32, @intCast(data.len));
        f.end(iloc);
        const iref = try f.begin("iref", true);
        const auxl = try f.begin("auxl", false);
        try f.put(u16, 2);
        try f.put(u16, references);
        for (0..references) |_| try f.put(u16, 1);
        f.end(auxl);
        f.end(iref);
        const iprp = try f.begin("iprp", false);
        const ipco = try f.begin("ipco", false);
        const ispe = try f.begin("ispe", true);
        try f.put(u32, 64);
        try f.put(u32, 64);
        f.end(ispe);
        const av1c = try f.begin("av1C", false);
        try f.put(u32, 0x81000c00);
        f.end(av1c);
        f.end(ipco);
        const ipma = try f.begin("ipma", true);
        try f.put(u32, lists);
        for (0..lists) |_| {
            try f.put(u16, 1);
            try f.b.appendSlice(gpa, &.{ 2, 1, 2 });
        }
        f.end(ipma);
        f.end(iprp);
        f.end(meta);
        const mdat = try f.begin("mdat", false);
        std.mem.writeInt(u32, f.b.items[place..][0..4], @intCast(f.b.items.len), .big);
        try f.b.appendSlice(gpa, data);
        f.end(mdat);
        return f.b.toOwnedSlice(gpa);
    }

    fn info(data: []const u8, lists: u32, references: u16) !void {
        const d = try make(data, lists, references);
        defer gpa.free(d);
        _ = try zi.info(gpa, d, .{});
    }
    fn decode(data: []const u8, limits: zi.Limits) !void {
        const d = try make(data, 1, 1);
        defer gpa.free(d);
        var p = try zi.decode(gpa, d, .{ .limits = limits });
        p.deinit(gpa);
    }
};

test "limits: AVIF items whose properties or references are repeated" {
    try Avif.info("", 1, 8192);
    try testing.expectError(error.TooLarge, Avif.info("", 1, 8193));
    // As libavif, which refuses a second list for the same item.
    try testing.expectError(error.Damaged, Avif.info("", 2, 1));
}

test "AVIF: a property that is not known is passed over, unless it is essential" {
    for ([_]bool{ false, true }) |essential| {
        const d = try Avif.make("", 1, 1);
        defer testing.allocator.free(d);
        const list = std.mem.indexOf(u8, d, "ipma").? + 4 + 4 + 4 + 2;
        try testing.expectEqualSlices(u8, &.{ 2, 1, 2 }, d[list..][0..3]);
        const known = std.mem.indexOf(u8, d, "av1C").?;
        d[known..][0..4].* = "abcd".*;
        if (essential) d[list + 2] |= 0x80;
        if (essential) try testing.expectError(error.Unsupported, zi.info(testing.allocator, d, .{})) else _ = zi.info(testing.allocator, d, .{}) catch |e| try testing.expect(e != error.Unsupported);
    }
}

test "limits: AV1 frames in one AVIF picture" {
    // An empty frame OBU, which cannot be decoded: the count has to come first.
    const frame = [2]u8{ 0x32, 0 };
    var d: [33][2]u8 = @splat(frame);
    try testing.expectError(error.Damaged, Avif.decode(std.mem.sliceAsBytes(d[0..32]), .{}));
    try testing.expectError(error.TooLarge, Avif.decode(std.mem.sliceAsBytes(&d), .{}));
    // Eight times the pixels of the largest picture are decoded at most.
    const small: zi.Limits = .{ .max_pixels = 64 * 64 };
    try testing.expectError(error.Damaged, Avif.decode(std.mem.sliceAsBytes(d[0..8]), small));
    try testing.expectError(error.TooLarge, Avif.decode(std.mem.sliceAsBytes(d[0..9]), small));
    // Frame headers of their own count as well.
    d[7] = .{ 0x1a, 0 };
    try testing.expectError(error.TooLarge, Avif.decode(std.mem.sliceAsBytes(&d), .{}));
}

test "limits: an AVIF animation that just fits is played" {
    const d = try read("avif/colors-animated-8bpc-alpha-exif-xmp.avif");
    defer testing.allocator.free(d);
    const i = try zi.info(testing.allocator, d, .{});
    // What may be shown may also be decoded: colour, alpha, and frames in between.
    const one = @as(u64, i.width) * i.height;
    const a = try zi.Animation.open(testing.allocator, d, .{ .limits = .{ .max_animation_pixels = one * (i.frames + 1) } });
    defer a.close();
    for (0..i.frames) |_| try testing.expect(try a.next() != null);
    try testing.expectEqual(null, try a.next());
}

test "a PNG's gamma and primaries, and a profile that cannot be used" {
    // 1/1.0 with sRGB's primaries: linear light. sRGB's curve gives 188 for 0.5 (IEC 61966-2-1).
    const linear = (try zi.icc.Transform.described(testing.allocator, .{ .gamma = 1, .primaries = .{ .{ 0.3127, 0.3290 }, .{ 0.64, 0.33 }, .{ 0.30, 0.60 }, .{ 0.15, 0.06 } } })).?;
    defer linear.deinit(testing.allocator);
    var p = [8]u8{ 128, 128, 128, 77, 255, 0, 0, 255 };
    linear.run(&p, &p);
    try testing.expectEqualSlices(u8, &.{ 188, 188, 188, 77, 255, 0, 0, 255 }, &p);
    try testing.expectEqual(null, try zi.icc.Transform.described(testing.allocator, .{ .gamma = 0.45455, .primaries = null }));
    try testing.expectError(error.Unusable, zi.icc.Transform.init(testing.allocator, "not a profile", .rgb));
    // A CMYK profile on an RGB picture.
    const d = try read("icc/CGATS001Compat-v2-micro.icc");
    defer testing.allocator.free(d);
    try testing.expectError(error.Unusable, zi.icc.Transform.init(testing.allocator, d, .rgb));
}

test "two turns make one" {
    const gpa = testing.allocator;
    for (1..9) |a| for (1..9) |b| {
        const x: zi.Orientation = @enumFromInt(a);
        const y: zi.Orientation = @enumFromInt(b);
        var one = try zi.Image.init(gpa, 3, 2);
        defer one.deinit(gpa);
        for (one.pixels, 0..) |*p, i| p.* = @intCast(i);
        var two = one;
        two.pixels = try gpa.dupe(u8, one.pixels);
        defer two.deinit(gpa);
        try one.turn(gpa, x);
        try one.turn(gpa, y);
        try two.turn(gpa, x.then(y));
        try testing.expectEqual(one.width, two.width);
        try testing.expectEqualSlices(u8, one.pixels, two.pixels);
    };
}
