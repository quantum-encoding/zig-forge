//! How much stack drawing takes at its deepest, for each way of getting there.
//!
//! usage: stack FONT.ttf [MAX_DEPTH]
//!
//! Fills a thread's stack with a pattern, draws a chain as deep as `max_depth` allows, and looks
//! how far down the pattern is gone.

const std = @import("std");
const svg = @import("zig_svg");

const size = 8 << 20;
const mark = 0xA5;
const head = "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'>";

/// `{d}` stands for the element's own number, then for the next one's.
const forms = [_][3][]const u8{
    .{ "g", "", "" },
    .{ "g with opacity", "", "" },
    .{ "svg", "", "" },
    .{ "svg, turned", "", "" },
    .{ "picture", "", "" },
    .{ "use", "<use id='c{d}' href='#c{d}'/>", "<use href='#c0'/>" },
    .{ "symbol", "<symbol id='c{d}'><use href='#c{d}' transform='rotate(1)'/></symbol>", "<use href='#c0'/>" },
    .{ "clip of clip", "<clipPath id='c{d}' clip-path='url(#c{d})'><rect width='9' height='9'/></clipPath>", "<rect width='9' height='9' clip-path='url(#c0)'/>" },
    .{ "clip in clip", "<clipPath id='c{d}'><rect width='9' height='9' clip-path='url(#c{d})'/></clipPath>", "<rect width='9' height='9' clip-path='url(#c0)'/>" },
    .{ "mask of mask", "<mask id='c{d}' mask='url(#c{d})'><rect width='9' height='9' fill='#fff'/></mask>", "<rect width='9' height='9' mask='url(#c0)'/>" },
    .{ "mask in mask", "<mask id='c{d}'><rect width='9' height='9' fill='#fff' mask='url(#c{d})'/></mask>", "<rect width='9' height='9' mask='url(#c0)'/>" },
    .{ "pattern", "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><rect width='9' height='9' stroke='url(#c{d})'/></pattern>", "<rect width='9' height='9' stroke='url(#c0)'/>" },
    .{ "pattern on pattern", "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><rect width='9' height='9' opacity='.9' fill='url(#c{d})'/></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
    .{ "marker", "<marker id='c{d}' orient='9' markerUnits='userSpaceOnUse' markerWidth='9' markerHeight='9'><path d='M0 0H9V9' opacity='.9' marker-start='url(#c{d})'/></marker>", "<path d='M0 0H9V9' marker-start='url(#c0)'/>" },
    .{ "text", "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><text y='9' opacity='.9' fill='url(#c{d})'>a</text></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
    .{ "g with a filter", "", "" },
    .{ "g with a filter, turned", "", "" },
    .{ "feImage", "<filter id='f{d}'><feImage href='#c{d}'/></filter>", "" },
    .{ "tspan", "", "" },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const max: u16 = if (argv.len > 2) try std.fmt.parseInt(u16, argv[2], 10) else 128;
    if (argv.len < 2) return error.Usage;
    var fonts: svg.Fonts = .{};
    try fonts.add(init.arena.allocator(), try std.Io.Dir.cwd().readFileAlloc(init.io, argv[1], init.arena.allocator(), .limited(1 << 24)));
    var worst: usize = 0;
    for (forms, 0..) |f, i| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // The deepest chain that is still drawn.
        var used: usize = 0;
        var depth: usize = @as(usize, max) + 8;
        while (depth > 0) : (depth -= 1) {
            var one: Run = .{ .max = max, .fonts = &fonts, .gpa = gpa, .source = try chain(a, i, depth) };
            const t = try std.Thread.spawn(.{ .stack_size = size }, Run.start, .{&one});
            t.join();
            used = @max(used, one.used);
            if (one.failed == null) break;
            if (one.failed.? != error.TooComplex) return one.failed.?;
        }
        std.debug.print("{s}: {d} KB, drawn with {d}\n", .{ f[0], used >> 10, depth });
        worst = @max(worst, used);
    }
    std.debug.print("most: {d} KB\n", .{worst >> 10});
}

const Run = struct {
    max: u16,
    fonts: *const svg.Fonts,
    gpa: std.mem.Allocator,
    source: []const u8,
    used: usize = 0,
    failed: ?anyerror = null,

    fn start(r: *Run) void {
        const top = @frameAddress();
        // Clear of this frame, and of the page at the end that cannot be written.
        const high = top - 4096;
        const low = top - size + (256 << 10);
        const all = @as([*]volatile u8, @ptrFromInt(low))[0 .. high - low];
        for (all) |*b| b.* = mark;
        r.draw() catch |e| {
            r.failed = e;
        };
        for (all, 0..) |*b, i| if (b.* != mark) {
            r.used = top - (low + i);
            return;
        };
    }

    noinline fn draw(r: *Run) !void {
        var s: svg.Svg = try .parse(r.gpa, r.source, .{ .fonts = r.fonts });
        defer s.deinit(r.gpa);
        var surface: svg.Surface = try .init(r.gpa, 20, 20);
        defer surface.deinit(r.gpa);
        try s.draw(r.gpa, surface, .{ .images = .{ .max_nesting = 255 }, .max_depth = r.max });
    }
};

fn chain(a: std.mem.Allocator, form: usize, depth: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (form == 4) {
        // Base64 of base64 grows by a third each time: four pictures, the rest groups.
        const shares = [_]usize{ depth / 5, depth / 5, depth / 5, depth / 5, depth - depth / 5 * 4 };
        var inner: []const u8 = "<rect width='9' height='9' stroke='red'/>";
        for (shares, 0..) |n, level| {
            out = .empty;
            try out.appendSlice(a, head);
            for (0..n) |_| try out.appendSlice(a, "<g opacity='.9'>");
            try out.appendSlice(a, inner);
            for (0..n) |_| try out.appendSlice(a, "</g>");
            try out.appendSlice(a, "</svg>");
            if (level == shares.len - 1) break;
            const e = std.base64.standard.Encoder;
            const text = try a.alloc(u8, e.calcSize(out.items.len));
            inner = try std.fmt.allocPrint(a, "<image width='20' height='20' href='data:;base64,{s}'/>", .{e.encode(text, out.items)});
        }
        return out.items;
    }
    try out.appendSlice(a, head);
    if (form < 4) {
        const all = [_][]const u8{ "<g>", "<g opacity='.9'>", "<svg viewBox='0 0 9 9' width='20' height='20'>", "<svg width='20' height='20' transform='rotate(1)'>" };
        const open = all[form];
        const close = if (form < 2) "</g>" else "</svg>";
        for (0..depth) |_| try out.appendSlice(a, open);
        try out.appendSlice(a, "<rect width='9' height='9' stroke='red' stroke-dasharray='1'/>");
        for (0..depth) |_| try out.appendSlice(a, close);
    } else if (std.mem.startsWith(u8, forms[form][0], "g with a filter")) {
        try out.appendSlice(a, "<filter id='f'><feDropShadow/></filter>");
        for (0..depth) |_| try out.appendSlice(a, if (std.mem.endsWith(u8, forms[form][0], "turned")) "<g filter='url(#f)' transform='rotate(1)'>" else "<g filter='url(#f)'>");
        try out.appendSlice(a, "<rect width='9' height='9' stroke='red' stroke-dasharray='1'/>");
        for (0..depth) |_| try out.appendSlice(a, "</g>");
    } else if (std.mem.eql(u8, forms[form][0], "feImage")) {
        // Only the first is shown.
        try out.appendSlice(a, "<use href='#c0'/><defs>");
        for (0..depth) |i| try out.print(a, "<filter id='f{d}' x='0' y='0'><feImage href='#c{d}'/></filter><rect id='c{d}' width='9' height='9' opacity='.9' filter='url(#f{d})'/>", .{ i, i + 1, i, i });
        try out.appendSlice(a, "</defs>");
    } else if (form == forms.len - 1) {
        try out.appendSlice(a, "<text y='9'>");
        for (0..depth) |_| try out.appendSlice(a, "<tspan>");
        try out.appendSlice(a, "a");
        for (0..depth) |_| try out.appendSlice(a, "</tspan>");
        try out.appendSlice(a, "</text>");
    } else {
        try out.appendSlice(a, "<defs>");
        for (0..depth) |i| {
            var parts = std.mem.splitSequence(u8, forms[form][1], "{d}");
            // The last one names itself, which ends the chain.
            try out.print(a, "{s}{d}{s}{d}{s}", .{ parts.next().?, i, parts.next().?, i + 1, parts.next().? });
        }
        try out.print(a, "</defs>{s}", .{forms[form][2]});
    }
    try out.appendSlice(a, "</svg>");
    return out.items;
}
