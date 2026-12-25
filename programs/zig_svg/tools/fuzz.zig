//! Damages SVG files and draws them, with every safety check on. One input in eight is made up
//! instead: long chains of references, long attributes, long selectors, and many of each.
//!
//! usage: fuzz SECONDS SEED DIRECTORY...
//!
//! The .ttf files in the directories are the fonts; one drawing in sixteen has a damaged one.
//!
//! Prints the seed of each failure and the slowest drawing. Checked besides safety: memory is
//! given back, colour never passes alpha, and the work limit bounds the time.

const std = @import("std");
const svg = @import("zig_svg");
const zr = @import("zraster");

const words = [_][]const u8{
    "1e999",                   "-1e30",                      "1e-30",                "0",                  "-0",                     "NaN",                   "999999999",        "100%",                   "1em",                                         "none",            "inherit",                               "url(#a)",        "url(#b)",                                    "#a",               "#b",               "currentColor",   "context-fill",
    "<g>",                     "</g>",                       "<use href=\"#a\"/>",   "<use href=\"#b\"/>", "<mask id=\"a\">",        "<clipPath id=\"b\">",   "</mask>",          "</clipPath>",            "<pattern id=\"a\" width=\"1\" height=\"1\">", "</pattern>",      "<symbol id=\"a\" viewBox=\"0 0 1 1\">", "</symbol>",      "<svg width=\"1e9\">",                        "</svg>",           "id=\"a\"",         "id=\"b\"",       "transform=\"scale(1e9)\"",
    "transform=\"rotate(1)\"", "stroke-dasharray=\"0.001\"", "stroke-width=\"1e9\"", "opacity=\"0.5\"",    "mask=\"url(#a)\"",       "clip-path=\"url(#b)\"", "fill=\"url(#a)\"", "marker-mid=\"url(#a)\"", "style=\"",                                    "&#x10ffff;",      "&amp;",                                 "<![CDATA[",      "]]>",                                        "<!--",             "-->",              "a9 9 0 1 1 9 9", "M0 0",
    "<text>",                  "</text>",                    "<tspan>",              "</tspan>",           "<textPath href=\"#a\">", "writing-mode=\"tb\"",   "rotate=\"9 8\"",   "textLength=\"99\"",      "dx=\"1 2 3\"",                                "font-size=\"0\"", "letter-spacing=\"-9\"",                 "\u{645}\u{631}", "\u{928}\u{92E}\u{938}\u{94D}\u{924}\u{947}", "\u{65E5}\u{672C}", "\u{200D}\u{FE0F}", "Z",              "q",
    "T",                       "C",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const keep = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(keep);
    if (argv.len < 4) return error.Usage;
    const seconds = try std.fmt.parseInt(i64, argv[1], 10);
    const seed = try std.fmt.parseInt(u64, argv[2], 10);
    var files: std.ArrayList([]const u8) = .empty;
    var fonts: std.ArrayList([]const u8) = .empty;
    for (argv[3..]) |path| {
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(keep);
        while (try walker.next(io)) |e| {
            if (e.kind == .file and std.mem.endsWith(u8, e.path, ".svg")) try files.append(keep, try dir.readFileAlloc(io, e.path, keep, .limited(1 << 20)));
            if (e.kind == .file and std.mem.endsWith(u8, e.path, ".ttf")) try fonts.append(keep, try dir.readFileAlloc(io, e.path, keep, .limited(1 << 24)));
        }
    }
    var good = svg.compare.families;
    for (fonts.items) |f| good.add(keep, f) catch continue;
    const from = std.Io.Clock.awake.now(io);
    var count: u64 = 0;
    var drawn: u64 = 0;
    var parsed: u64 = 0;
    var slowest: i96 = 0;
    var slowest_seed: u64 = 0;
    while (from.untilNow(io, .awake).nanoseconds < @as(i96, seconds) * std.time.ns_per_s) : (count += 1) {
        const s = seed *% 1_000_003 +% count;
        var prng: std.Random.DefaultPrng = .init(s);
        const r = prng.random();
        // Printed first, so that a crash names its input.
        if (argv.len == 4 and std.mem.eql(u8, argv[1], "0")) std.debug.print("{d}\n", .{s});
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const long = r.uintLessThan(u8, 8) == 0;
        const source = if (long) (if (r.boolean()) try lengthy(arena.allocator(), r) else try filtered(arena.allocator(), r)) else try damage(arena.allocator(), r, files.items);
        last = s;
        var set = good;
        if (fonts.items.len > 0 and r.uintLessThan(u8, 16) == 0) {
            const bytes = try arena.allocator().dupe(u8, fonts.items[r.uintLessThan(usize, fonts.items.len)]);
            for (0..r.intRangeAtMost(usize, 1, 40)) |_| {
                // The tables that say where things are matter most, and are at the front.
                const at = r.uintLessThan(usize, if (r.boolean()) @min(bytes.len, 4096) else bytes.len);
                bytes[at] = if (r.boolean()) 0xFF else r.int(u8);
            }
            set = svg.compare.families;
            set.add(arena.allocator(), bytes) catch {
                set = good;
            };
        }
        const start = std.Io.Clock.awake.now(io);
        const got = try one(init.gpa, r, source, &set);
        parsed += @intFromBool(got != .refused);
        drawn += @intFromBool(got == .drawn);
        const took = start.untilNow(io, .awake).nanoseconds;
        // The limits below are 0.15 s of work; what takes longer than this was not paid for.
        if (took > 3 * std.time.ns_per_s) {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "unpaid.svg", .data = source });
            @panic("much slower than the work allowed");
        }
        if (took > slowest) {
            slowest = took;
            slowest_seed = s;
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena.allocator(), "slowest-{d}.svg", .{seed}), .data = source });
        }
    }
    std.debug.print("seed {d}: {d} inputs, {d} read, {d} drawn, slowest {d} ms ({d})\n", .{ seed, count, parsed, drawn, @divTrunc(slowest, 1_000_000), slowest_seed });
}

var last: u64 = 0;

pub const panic = std.debug.FullPanic(struct {
    fn f(message: []const u8, address: ?usize) noreturn {
        std.debug.print("input {d}\n", .{last});
        std.debug.defaultPanic(message, address);
    }
}.f);

fn damage(a: std.mem.Allocator, r: std.Random, files: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, files[r.uintLessThan(usize, files.len)]);
    for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
        if (out.items.len == 0) break;
        const at = r.uintLessThan(usize, out.items.len);
        const len = @min(out.items.len - at, r.uintLessThan(usize, 60));
        switch (r.uintLessThan(u8, 8)) {
            0 => out.items[at] = r.int(u8),
            1 => try out.insertSlice(a, at, words[r.uintLessThan(usize, words.len)]),
            // A value, whole.
            2, 3, 4 => {
                const open = std.mem.indexOfScalarPos(u8, out.items, at, '"') orelse continue;
                const close = std.mem.indexOfScalarPos(u8, out.items, open + 1, '"') orelse continue;
                try out.replaceRange(a, open + 1, close - open - 1, words[r.uintLessThan(usize, 17)]);
            },
            5 => try out.replaceRange(a, at, len, ""),
            6 => {
                // A line of another file, or of this one.
                const other = files[r.uintLessThan(usize, files.len)];
                var lines = std.mem.splitScalar(u8, other, '\n');
                var pick = r.uintLessThan(usize, 20);
                while (lines.next()) |l| {
                    if (pick == 0) {
                        const here = std.mem.indexOfScalarPos(u8, out.items, at, '\n') orelse break;
                        try out.insertSlice(a, here, l);
                        break;
                    }
                    pick -= 1;
                }
            },
            else => {
                // A number, digit by digit.
                const digit = std.mem.indexOfAnyPos(u8, out.items, at, "0123456789") orelse continue;
                out.items[digit] = "0123456789.-e%"[r.uintLessThan(usize, 14)];
            },
        }
    }
    return out.items;
}

/// Up to about 300 KB. What grows with the product of two lengths takes far too long at this size.
fn lengthy(a: std.mem.Allocator, r: std.Random) ![]u8 {
    const ways = [_][]const u8{ "href", "clip-path", "mask", "fill", "stroke", "marker-mid", "marker-start", "style" };
    const tags = [_][]const u8{ "g", "use", "clipPath", "mask", "pattern", "marker", "symbol", "linearGradient", "radialGradient", "svg", "switch", "path", "rect", "stop", "q", "image", "text", "tspan", "textPath", "tref" };
    const names = [_][]const u8{ "filter", "values", "transform", "gradientTransform", "patternTransform", "class", "systemLanguage", "requiredFeatures", "d", "points", "stroke-dasharray", "fill", "href", "viewBox", "orient", "font-size", "style", "clip-path", "transform-origin", "preserveAspectRatio", "x", "q", "dx", "rotate", "font-family", "font-weight", "letter-spacing", "baseline-shift", "text-decoration", "textLength", "writing-mode", "startOffset" };
    const bits = [_][]const u8{ "blur(1px) ", "url(#c0) ", "scale(1)", "a ", " ", "fill:red;", "1 ", "M0 0C9 0 0 9 9 9", "url(#a)", "de,", "a", "none ", "h1", "underline ", "vertical-rl", "'x',", "bolder", "super" };
    const joints = [_][]const u8{ "+", "~", " ", ">", ",", "" };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<svg xmlns='http://www.w3.org/2000/svg' width='90' height='60'>");
    if (r.boolean()) {
        try out.appendSlice(a, "<style>");
        const parts = [_][]const u8{ "*", ".a", ".z", "g", "path", "[q]", "[q*=ab]", "[class~=z]", ":first-child", "#c1", "q" };
        const part = parts[r.uintLessThan(usize, parts.len)];
        const joint = joints[r.uintLessThan(usize, joints.len)];
        for (0..length(r)) |_| {
            try out.appendSlice(a, part);
            // Rules, or one long selector.
            try out.appendSlice(a, if (joint.len == 0) "{fill:red}" else joint);
        }
        try out.appendSlice(a, "g{font:normal 9px x;opacity:inherit}</style>");
    }
    for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
        const tag = tags[r.uintLessThan(usize, tags.len)];
        const way = ways[r.uintLessThan(usize, ways.len)];
        const linked = std.mem.eql(u8, way, "href");
        const inner = r.boolean();
        const count = length(r);
        for (0..count) |i| {
            try out.print(a, "<{s} id='c{d}' width='9' height='9' ", .{ tag, i });
            const next = if (r.uintLessThan(u8, 50) == 0) r.uintLessThan(usize, count) else i + 1;
            if (inner) try out.print(a, "><path d='M0 0h9v9' ", .{});
            if (linked and inner) try out.print(a, "/><use href='#c{d}'/></{s}>", .{ next, tag }) else {
                try if (linked) out.print(a, "href='#c{d}'/>", .{next}) else out.print(a, "{s}='url(#c{d})'/>", .{ way, next });
                if (inner) try out.print(a, "</{s}>", .{tag});
            }
        }
    }
    // One element with long attributes, shown many times.
    try out.print(a, "<{s} id='p' ", .{tags[r.uintLessThan(usize, tags.len)]});
    const from = out.items.len;
    try out.print(a, "{s}='", .{names[r.uintLessThan(usize, names.len)]});
    const bit = bits[r.uintLessThan(usize, bits.len)];
    for (0..length(r)) |_| try out.appendSlice(a, bit);
    try out.appendSlice(a, "'/>");
    if (r.boolean()) try out.print(a, "<g {s}", .{try a.dupe(u8, out.items[from .. out.items.len - 2])}) else try out.appendSlice(a, "<g>");
    if (std.mem.endsWith(u8, out.items, "'")) try out.appendSlice(a, ">");
    const all = [_][]const u8{ "<use href='#p'/>", "<rect width='9' height='9' fill='url(#p)'/>", "<path d='M0 0h9v9' clip-path='url(#p)'/>", "<path d='M0 0h9v9' mask='url(#c0)'/>", "<rect width='9' height='9' stroke='url(#c0)'/>", "<path d='M0 0h1h1h1h1' marker-mid='url(#p)'/>", "<q/>x", "<use href='#c0'/>", "<text>a</text>", "<text x='1 2 3' y='9'>a b<tspan dy='1'>fi</tspan></text>", "<text><textPath path='M0 0h90'>abc</textPath></text>", "<text y='9' text-decoration='underline'>\u{645}\u{631}\u{62D}\u{628}\u{627}</text>", "<text><tspan>a<tspan>b" };
    const shown = all[r.uintLessThan(usize, all.len)];
    for (0..length(r)) |_| try out.appendSlice(a, shown);
    try out.appendSlice(a, "</g></svg>");
    return out.items;
}

/// A filter made of any steps with any numbers, on something small.
fn filtered(a: std.mem.Allocator, r: std.Random) ![]u8 {
    const tags = [_][]const u8{ "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite", "feConvolveMatrix", "feDiffuseLighting", "feDisplacementMap", "feDropShadow", "feFlood", "feGaussianBlur", "feImage", "feMerge", "feMorphology", "feOffset", "feSpecularLighting", "feTile", "feTurbulence" };
    const numbers = [_][]const u8{ "0", "1", "-1", ".5", "3", "7.5", "40", "300", "-300", "1e9", "-1e9", "1e30", "1e-30", "50%", "x", "" };
    const names = [_][]const u8{ "x", "y", "width", "height", "dx", "dy", "stdDeviation", "radius", "scale", "baseFrequency", "numOctaves", "seed", "order", "targetX", "targetY", "divisor", "bias", "k1", "k2", "k3", "k4", "surfaceScale", "specularExponent", "specularConstant", "diffuseConstant", "values" };
    const others = [_][]const u8{ "in='SourceAlpha'", "in='SourceGraphic'", "in2='r1'", "in='r3'", "in2='SourceGraphic'", "operator='dilate'", "operator='arithmetic'", "operator='xor'", "edgeMode='wrap'", "edgeMode='mirror'", "edgeMode='none'", "preserveAlpha='true'", "kernelMatrix='1 2 3 4 5 6 7 8 9'", "order='3 3'", "type='fractalNoise'", "type='hueRotate'", "type='saturate'", "stitchTiles='stitch'", "mode='hue'", "href='#e'", "href='#p'", "color-interpolation-filters='sRGB'", "xChannelSelector='R'", "yChannelSelector='G'", "flood-opacity='.5'" };
    const inner = [_][]const u8{ "", "<feMergeNode in='r0'/><feMergeNode/>", "<fePointLight x='9' y='9' z='1e30'/>", "<feSpotLight x='20' y='20' z='9' limitingConeAngle='20' specularExponent='1e9'/>", "<feDistantLight azimuth='1e9' elevation='30'/>", "<feFuncR type='table' tableValues='1 0 1'/><feFuncA type='gamma' exponent='-1'/>", "<feFuncG type='discrete' tableValues='1e30 -1e30'/>" };
    const pick = struct {
        fn f(q: std.Random, list: []const []const u8) []const u8 {
            return list[q.uintLessThan(usize, list.len)];
        }
    }.f;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<svg xmlns='http://www.w3.org/2000/svg' width='90' height='60'><g id='p'><circle r='20' cx='30' cy='30' fill='red' opacity='.7'/></g><rect id='e' width='20' height='20' filter='url(#f)'/>");
    try out.print(a, "<filter id='f' {s} {s}", .{ if (r.boolean()) "primitiveUnits='objectBoundingBox'" else "", if (r.boolean()) "filterUnits='userSpaceOnUse'" else "" });
    for ([_][]const u8{ "x", "y", "width", "height" }) |n| if (r.uintLessThan(u8, 3) == 0) try out.print(a, " {s}='{s}'", .{ n, pick(r, &numbers) });
    try out.appendSlice(a, ">");
    for (0..r.intRangeAtMost(usize, 1, 8)) |i| {
        const tag = pick(r, &tags);
        try out.print(a, "<{s} result='r{d}'", .{ tag, i });
        // Twice the same attribute would not be read at all.
        const first = r.uintLessThan(usize, names.len);
        for (0..r.uintLessThan(usize, 12)) |k| try out.print(a, " {s}='{s}{s}{s}'", .{ names[(first + k) % names.len], pick(r, &numbers), if (r.boolean()) " " else "", if (r.boolean()) pick(r, &numbers) else "" });
        try out.print(a, " {s}>{s}</{s}>", .{ if (r.boolean()) pick(r, &others) else "", pick(r, &inner), tag });
    }
    try out.appendSlice(a, "</filter>");
    const ways = [_][]const u8{ "", "transform='rotate(30)'", "transform='scale(-3 .01)'", "transform='skewX(80)'", "transform='scale(1e6)'", "opacity='.5'", "clip-path='url(#f)'" };
    const uses = [_][]const u8{ "url(#f)", "url(#f) blur(3px)", "drop-shadow(1e9px 3px 2px red) url(#f)", "hue-rotate(1e30deg) url(#f) url(#f)" };
    try out.print(a, "<g filter='{s}' {s}><use href='#p' filter='{s}' {s}/></g></svg>", .{ pick(r, &uses), pick(r, &ways), if (r.boolean()) pick(r, &uses) else "none", pick(r, &ways) });
    return out.items;
}

fn length(r: std.Random) usize {
    return @as(usize, 1) << r.uintLessThan(u4, 13);
}

const Outcome = enum { refused, stopped, drawn };

fn one(gpa: std.mem.Allocator, r: std.Random, source: []const u8, fonts: *const svg.Fonts) !Outcome {
    // Now and then memory runs out.
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(usize, 200) else std.math.maxInt(usize) });
    const a = failing.allocator();
    defer if (failing.allocated_bytes != failing.freed_bytes) @panic("memory not given back");
    var s = svg.Svg.parse(a, source, .{ .max_work = 50_000_000, .fonts = fonts }) catch return .refused;
    defer s.deinit(a);
    var pixels: [96 * 64]u32 = @splat(0);
    const surface = try svg.Surface.fromSlice(&pixels, 96, 64, 96);
    s.draw(a, surface, .{ .max_work = 100_000_000, .max_memory = 32 << 20 }) catch return .stopped;
    for (pixels) |p| {
        const most = zr.color.alpha(p);
        if (zr.color.red(p) > most or zr.color.green(p) > most or zr.color.blue(p) > most) @panic("colour passes alpha");
    }
    return .drawn;
}
