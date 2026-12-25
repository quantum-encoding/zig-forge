//! The rendered sample: five scripts, both directions, on one canvas.
const std = @import("std");
const shape = @import("zig_shape");
const draw = @import("zig_shape_draw");
const zfont = @import("zfont");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const bundled = @import("zfont_bundled");
const vectors = @import("shape_vectors");
const goldens = @import("goldens");
const build_options = @import("build_options");
const testing = std.testing;

var faces: [5]draw.Face = undefined;

fn choose(s: shape.Script) draw.Choice {
    return .{ .fallback = &faces[0], .face = switch (s) {
        .deva => &faces[1],
        .arab => &faces[2],
        .hebr => &faces[3],
        .thai => &faces[4],
        else => &faces[0],
    } };
}

const Line = struct { text: []const u8, direction: shape.bidi.Direction };
const lines = [_]Line{
    .{ .text = "Shaped by zig_shape: office, AVATAR", .direction = .ltr },
    .{ .text = "हिन्दी: सभी मनुष्यों को कर्त्तृ द्ध्र्य क्षत्रिय", .direction = .ltr },
    .{ .text = "العربية: بِسْمِ ٱللَّهِ وعددها 123 كلمة (ABC) لا", .direction = .rtl },
    .{ .text = "עברית: בְּרֵאשִׁית בָּרָא 2026 (zig) אֱלֹהִים", .direction = .rtl },
    .{ .text = "ไทย: น้ำ ที่นี่ ป้ำ ญู ฐุ ฟื้น", .direction = .ltr },
    .{ .text = "Mixed: שלום, नमस्ते, سلام and สวัสดี.", .direction = .ltr },
};

fn sample(gpa: std.mem.Allocator, s: zr.Surface) anyerror!void {
    var in: std.Io.Reader = .fixed(vectors.noto_fonts);
    var xz = try std.compress.xz.Decompress.init(&in, gpa, try gpa.alloc(u8, 1 << 16));
    defer xz.deinit();
    const blob = try xz.reader.allocRemaining(gpa, .limited(16 << 20));
    defer gpa.free(blob);
    faces[0] = try .init(0, bundled.inter_regular);
    var index = std.mem.tokenizeScalar(u8, vectors.noto_index, '\n');
    for (faces[1..], 1..) |*f, i| {
        var fields = std.mem.splitScalar(u8, index.next().?, '\t');
        _ = fields.next();
        const off = try std.fmt.parseInt(usize, fields.next().?, 10);
        f.* = try .init(@intCast(i), blob[off..][0..try std.fmt.parseInt(usize, fields.next().?, 10)]);
    }
    var cache = try zfont.GlyphCache.init(gpa, 512, 4);
    defer cache.deinit();
    const canvas = zr.Canvas.init(s);
    canvas.fillSrc(s.bounds(), zr.color.rgb(0xFFFFFF));
    var y: i32 = 44;
    for (lines) |l| {
        var cps: [256]u32 = undefined;
        var n: usize = 0;
        var it = (try std.unicode.Utf8View.init(l.text)).iterator();
        while (it.nextCodepoint()) |cp| : (n += 1) cps[n] = cp;
        const x: i32 = if (l.direction == .rtl) (@as(i32, @intCast(s.width)) - 20) * 64 else 20 * 64;
        _ = try draw.line(gpa, canvas, &cache, choose, 28, cps[0..n], l.direction, x, y, zr.color.rgb(0x101820));
        y += 56;
    }
}

const scenes = [_]harness.Scene{.{ .name = "sample", .width = 720, .height = 350, .render = sample }};

test "golden: five scripts, both directions" {
    try harness.check(testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
