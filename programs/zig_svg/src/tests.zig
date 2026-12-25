//! What `zig build test` runs besides the tests beside the code.

const std = @import("std");
const svg = @import("root.zig");
const zr = @import("zraster");
const zi = @import("zig_image");
const compare = @import("compare.zig");
const xml = svg.xml;
const testing = std.testing;
const gpa = testing.allocator;
const Dir = std.Io.Dir;

test {
    _ = @import("path.zig");
    _ = @import("shader.zig");
}

/// The fonts in testdata, for as long as `arena`.
fn testFonts(arena: *std.heap.ArenaAllocator) !svg.Fonts {
    var dir = try Dir.cwd().openDir(testing.io, "testdata/fonts", .{ .iterate = true });
    defer dir.close(testing.io);
    return compare.fontsIn(testing.io, arena.allocator(), dir);
}

fn sameAsPictures(folder: []const u8, least: usize) !void {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    var dir = try Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var count: usize = 0;
    var failed: usize = 0;
    while (try walker.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.path, ".svg")) continue;
        const source = try dir.readFileAlloc(io, e.path, gpa, .limited(1 << 20));
        defer gpa.free(source);
        var name: [256]u8 = undefined;
        const png = try dir.readFileAlloc(io, try std.fmt.bufPrint(&name, "{s}.png", .{e.path[0 .. e.path.len - 4]}), gpa, .limited(1 << 20));
        defer gpa.free(png);
        count += 1;
        const r = compare.run(gpa, source, png, &fonts) catch |err| {
            std.debug.print("{s}: {t}\n", .{ e.path, err });
            failed += 1;
            continue;
        };
        if (r.different > compare.allowed) {
            std.debug.print("{s}: {d} pixels differ\n", .{ e.path, r.different });
            failed += 1;
        }
    }
    try testing.expect(count >= least);
    try testing.expectEqual(0, failed);
}

test "resvg: stored files look like its pictures" {
    try sameAsPictures("testdata/resvg", 490);
}

test "resvg: text on a path looks like its pictures with exact lengths" {
    try sameAsPictures("testdata/paths", 14);
}

// ---- XML ------------------------------------------------------------------------------------------

fn refused(want: anyerror, source: []const u8) !void {
    var d = xml.Document.parse(gpa, source, .{}, null) catch |e| return testing.expectEqual(want, e);
    d.deinit(gpa);
    return error.Accepted;
}

test "XML: what is not well-formed is refused" {
    // One case for each rule of XML 1.0 and Namespaces that the reader checks. The W3C suite
    // (tools/xml-suite.zig) has a thousand more.
    for ([_][]const u8{
        "",                   "text",                                       "<a>",                        "<a></b>",            "<a/><b/>",
        "<a b=1/>",           "<a b/>",                                     "<a b='1' b='2'/>",           "<a b='<'/>",         "<a>&b;</a>",
        "<a>&amp</a>",        "<a>&#0;</a>",                                "<a>&#xD800;</a>",            "<a>&#x110000;</a>",  "<a>]]></a>",
        "<a><!-- -- --></a>", "<a><?xml version='1.0'?></a>",               " <?xml version='1.0'?><a/>", "<a>\x01</a>",        "<a>\xff</a>",
        "<a>\xc0\x80</a>",    "<a>\xed\xa0\x80</a>",                        "<1a/>",                      "<a b='1'c='2'/>",    "<x:a/>",
        "<a xmlns:b=''/>",    "<a xmlns:p='u' xmlns:q='u' p:b='' q:b=''/>", "<a:b:c xmlns:a='u'/>",       "<a xmlns:xml='u'/>", "<a xmlns:xmlns='u'/>",
        "<a><![CDATA[</a>",   "<a>&#99999999999999999999;</a>",
    }) |s| refused(error.Malformed, s) catch |e| {
        std.debug.print("{s}\n", .{s});
        return e;
    };
}

test "XML: no internal subset, so no entities to multiply and no files to name" {
    try refused(error.InternalSubset, "<!DOCTYPE a [<!ENTITY b 'c'>]><a>&b;</a>");
    try refused(error.InternalSubset, "<!DOCTYPE a [<!ENTITY b SYSTEM 'file:///etc/passwd'>]><a>&b;</a>");
    try refused(error.InternalSubset, "<!DOCTYPE a SYSTEM 'x' []><a/>");
    var d: xml.Document = try .parse(gpa, "<!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://localhost/x.dtd'><svg/>", .{}, null);
    d.deinit(gpa);
}

test "XML: values, references and line ends" {
    var d: xml.Document = try .parse(gpa, "<a b=' x\ty\r\nz&#10;&lt;' xmlns:p='u' p:b='2'>1\r\n2\r3&#13;<![CDATA[<&]]></a>", .{}, null);
    defer d.deinit(gpa);
    try testing.expectEqualStrings(" x y z\n<", d.attribute(0, "", "b").?);
    try testing.expectEqualStrings("2", d.attribute(0, "u", "b").?);
    try testing.expectEqualStrings("1\n2\n3\r<&", d.nodes[1].text);
}

test "XML: limits" {
    const parse = struct {
        fn f(source: []const u8, l: xml.Limits) !void {
            var d = xml.Document.parse(gpa, source, l, null) catch |e| return testing.expectEqual(error.TooLarge, e);
            d.deinit(gpa);
            return error.Accepted;
        }
    }.f;
    try parse("<a><b/></a>", .{ .max_nodes = 1 });
    try parse("<a><b><c/></b></a>", .{ .max_depth = 2 });
    try parse("<a b='' c=''/>", .{ .max_attributes_per_element = 1 });
    try parse("<a b=''><b b=''/></a>", .{ .max_attributes = 1 });
    try parse("<a/>", .{ .max_bytes = 3 });
}

// ---- hostile documents ----------------------------------------------------------------------------

const head = "<svg xmlns='http://www.w3.org/2000/svg' width='100' height='100'>";

const Result = enum { drawn, too_complex };

/// Draws with little work and memory allowed: every document here must end one way or the other.
fn end(source: []const u8) !Result {
    return endWith(source, null);
}

fn endWith(source: []const u8, fonts: ?*const svg.Fonts) !Result {
    var s: svg.Svg = try .parse(gpa, source, .{ .max_work = 20_000_000, .fonts = fonts });
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 100, 100);
    defer surface.deinit(gpa);
    s.draw(gpa, surface, .{ .max_work = 30_000_000, .max_memory = 8 << 20 }) catch |e| return switch (e) {
        error.TooComplex => .too_complex,
        error.OutOfMemory => e,
    };
    return .drawn;
}

test "hostile: references in a circle end" {
    for ([_][]const u8{
        "<use id='a' href='#a'/>",
        "<g id='a'><use href='#a'/></g>",
        "<use id='a' href='#b'/><use id='b' href='#a'/>",
        "<symbol id='a'><use href='#b'/></symbol><symbol id='b'><use href='#a'/></symbol><use href='#a'/>",
        "<mask id='a'><rect width='9' height='9' mask='url(#a)'/></mask><rect width='9' height='9' mask='url(#a)'/>",
        "<mask id='a' mask='url(#a)'/><rect width='9' height='9' mask='url(#a)'/>",
        "<clipPath id='a' clip-path='url(#b)'/><clipPath id='b' clip-path='url(#a)'/><rect width='9' height='9' clip-path='url(#a)'/>",
        "<pattern id='a' width='9' height='9'><rect width='9' height='9' fill='url(#a)'/></pattern><rect width='9' height='9' fill='url(#a)'/>",
        "<pattern id='a' href='#b'/><pattern id='b' href='#a'/><rect width='9' height='9' fill='url(#a)'/>",
        "<linearGradient id='a' href='#b'/><radialGradient id='b' href='#a'/><rect width='9' height='9' fill='url(#a)'/>",
        "<marker id='a'><path d='M0 0L1 1' marker-start='url(#a)'/></marker><path d='M0 0L1 1' marker-start='url(#a)'/>",
        "<svg id='a'><use href='#a'/></svg>",
    }) |body| {
        const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
        defer gpa.free(source);
        try testing.expectEqual(.drawn, end(source));
    }
}

test "hostile: references that multiply are stopped" {
    // Each level shows the one before ten times.
    for ([_][2][]const u8{
        .{ "<g id='l{d}'>", "<use href='#l{d}'/>" },
        .{ "<g id='l{d}'>", "<use href='#l{d}' opacity='.5'/>" },
    }) |form| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, head ++ "<defs><g id='l0'/>");
        for (1..12) |i| {
            const open = std.mem.indexOf(u8, form[0], "{d}").?;
            try out.print(gpa, "{s}{d}{s}", .{ form[0][0..open], i, form[0][open + 3 ..] });
            const at = std.mem.indexOf(u8, form[1], "{d}").?;
            for (0..10) |_| try out.print(gpa, "{s}{d}{s}", .{ form[1][0..at], i - 1, form[1][at + 3 ..] });
            try out.appendSlice(gpa, "</g>");
        }
        try out.appendSlice(gpa, "</defs><use href='#l11'/></svg>");
        try testing.expectEqual(.too_complex, end(out.items));
    }
}

test "hostile: numbers without measure" {
    for ([_][]const u8{
        "<rect width='1e308' height='1e308' rx='1e300' stroke='red' stroke-width='1e300'/>",
        "<rect x='-1e999' width='nan' height='inf'/>",
        "<circle r='1e30' fill='none' stroke='red' stroke-width='1e-300' stroke-dasharray='1e-300'/>",
        "<g transform='scale(1e300)'><g transform='scale(1e300)'><rect width='1' height='1'/></g></g>",
        "<g transform='scale(1e-200)'><g transform='scale(1e-200)'><rect width='1' height='1' stroke='red'/></g></g>",
        "<path d='M0 0A1e300 1e-300 1e300 1 1 1e300 1e300C1e300 -1e300 1e300 1e300 -1e300 0Z' stroke='red'/>",
        "<pattern id='p' width='1e-9' height='1e-9' patternUnits='userSpaceOnUse'><rect width='1' height='1'/></pattern><rect width='9' height='9' fill='url(#p)'/>",
        "<pattern id='p' width='1e9' height='1e9' patternUnits='userSpaceOnUse'><rect width='1' height='1'/></pattern><rect width='9' height='9' fill='url(#p)'/>",
        "<radialGradient id='g' r='1e-300' fx='1e300'><stop/><stop offset='1'/></radialGradient><rect width='9' height='9' fill='url(#g)'/>",
        "<svg width='1e300' height='1e300' viewBox='1e300 0 1e-300 1'><rect width='1' height='1'/></svg>",
        "<path d='M0 0L1 1' stroke='red' stroke-dasharray='1' stroke-dashoffset='1e300' pathLength='1e-300'/>",
    }) |body| {
        const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
        defer gpa.free(source);
        _ = end(source) catch |e| {
            std.debug.print("{s}\n", .{body});
            return e;
        };
    }
    try testing.expectEqual(.too_complex, end(head ++ "<path d='M0 0H100' stroke='red' stroke-dasharray='1e-9'/></svg>"));
    try testing.expectEqual(.drawn, end(head ++ "<circle r='70' fill='none' stroke='red' stroke-width='1e999'/></svg>"));
}

test "hostile: long edges side by side are paid for on every line" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, head ++ "<path d='M0 0");
    for (0..10_000) |_| try out.appendSlice(gpa, "V100H1V0H0");
    try out.appendSlice(gpa, "'/></svg>");
    try testing.expectEqual(.too_complex, end(out.items));
}

test "hostile: long selectors and deep trees" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, head ++ "<style>");
    for (0..400) |_| try out.appendSlice(gpa, "g ");
    try out.appendSlice(gpa, "x{fill:red}</style>");
    for (0..400) |_| try out.appendSlice(gpa, "<g>");
    for (0..2000) |_| try out.appendSlice(gpa, "<g/>");
    for (0..400) |_| try out.appendSlice(gpa, "</g>");
    try out.appendSlice(gpa, "</svg>");
    _ = end(out.items) catch |e| try testing.expectEqual(error.TooComplex, e);
}

/// A document from pieces, each repeated.
fn repeated(pieces: []const struct { []const u8, usize }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    for (pieces) |p| for (0..p[1]) |_| try out.appendSlice(gpa, p[0]);
    try out.appendSlice(gpa, "</svg>");
    return out.toOwnedSlice(gpa);
}

test "hostile: a selector of any length needs no more stack" {
    for ([_][]const u8{ "*+", "*~", "* ", "*>" }) |part| {
        const source = try repeated(&.{ .{ "<style>", 1 }, .{ part, 100_000 }, .{ "*{fill:red}</style>", 1 }, .{ "<q/>", 100_000 }, .{ "<g/>", 1 } });
        defer gpa.free(source);
        try testing.expectEqual(.drawn, end(source));
    }
    // Two rules, of 64 parts and of 65: only the first counts.
    const source = try repeated(&.{
        .{ "<style>", 1 },  .{ "*+", 63 },    .{ "rect{fill:none}", 1 },                                             .{ "*+", 64 }, .{ "path{fill:none}", 1 },
        .{ "</style>", 1 }, .{ "<q/>", 100 }, .{ "<rect width='50' height='100'/><path d='M50 0H100V100H50'/>", 1 },
    });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{});
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 100, 100);
    defer surface.deinit(gpa);
    try s.draw(gpa, surface, .{});
    try testing.expectEqual(0, surface.pixels[5025]);
    try testing.expect(surface.pixels[5075] != 0);
}

test "hostile: long chains of references are cut off by depth" {
    for ([_][2][]const u8{
        .{ "<clipPath id='c{d}' clip-path='url(#c{d})'/>", "<rect width='9' height='9' clip-path='url(#c0)'/>" },
        .{ "<clipPath id='c{d}'><rect width='9' height='9' clip-path='url(#c{d})'/></clipPath>", "<rect width='9' height='9' clip-path='url(#c0)'/>" },
        .{ "<mask id='c{d}' mask='url(#c{d})'><rect/></mask>", "<rect width='9' height='9' mask='url(#c0)'/>" },
        .{ "<mask id='c{d}'><rect width='9' height='9' mask='url(#c{d})'/></mask>", "<rect width='9' height='9' mask='url(#c0)'/>" },
        .{ "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><rect width='9' height='9' fill='url(#c{d})'/></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
        .{ "<marker id='c{d}'><path d='M0 0H1' marker-start='url(#c{d})'/></marker>", "<path d='M0 0H1' marker-start='url(#c0)'/>" },
        .{ "<symbol id='c{d}'><use href='#c{d}'/></symbol>", "<use href='#c0'/>" },
        .{ "<use id='c{d}' href='#c{d}'/>", "" },
    }) |form| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, head ++ "<defs>");
        for (0..20_000) |i| {
            var parts = std.mem.splitSequence(u8, form[0], "{d}");
            try out.print(gpa, "{s}{d}{s}{d}{s}", .{ parts.next().?, i, parts.next().?, i + 1, parts.next().? });
        }
        try out.print(gpa, "</defs>{s}<use href='#c0'/></svg>", .{form[1]});
        testing.expectEqual(.too_complex, end(out.items)) catch |e| {
            std.debug.print("{s}\n", .{form[0]});
            return e;
        };
    }
    // Gradients follow 64 and then do without.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    for (0..20_000) |i| try out.print(gpa, "<linearGradient id='c{d}' href='#c{d}'/>", .{ i, i + 1 });
    try out.appendSlice(gpa, "<rect width='9' height='9' fill='url(#c0)'/></svg>");
    try testing.expectEqual(.drawn, end(out.items));
}

test "hostile: reading text again and again is paid for" {
    const Case = struct { name: []const u8, pieces: []const struct { []const u8, usize }, parsing: bool = false };
    const many = 3_000;
    for ([_]Case{
        .{ .name = "class", .parsing = true, .pieces = &.{ .{ "<style>", 1 }, .{ ".z{fill:red}", 1000 }, .{ "</style><path class='", 1 }, .{ "a ", 20_000 }, .{ "'/>", 1 } } },
        .{ .name = "word", .parsing = true, .pieces = &.{ .{ "<style>", 1 }, .{ "[q~=z]{fill:red}", 1000 }, .{ "</style><path q='", 1 }, .{ "a ", 20_000 }, .{ "'/>", 1 } } },
        .{ .name = "substring", .parsing = true, .pieces = &.{ .{ "<style>[q*='b", 1 }, .{ "a", 10_000 }, .{ "']{fill:red}</style><path q='", 1 }, .{ "a", 20_000 }, .{ "'/>", 1 } } },
        .{ .name = "text between", .parsing = true, .pieces = &.{ .{ "<style>", 1 }, .{ "rect:first-child{fill:red}", 1000 }, .{ "</style>", 1 }, .{ "x<!---->", 21_000 }, .{ "<rect/>", 1 } } },
        .{ .name = "font", .parsing = true, .pieces = &.{ .{ "<style>g{font:", 1 }, .{ "normal ", 3000 }, .{ "1px a}</style>", 1 }, .{ "<g/>", many } } },
        .{ .name = "declarations", .parsing = true, .pieces = &.{ .{ "<style>g{", 1 }, .{ "fill:red;", 200 }, .{ "}</style>", 1 }, .{ "<g/>", many } } },
        .{ .name = "transform", .pieces = &.{ .{ "<defs><path id='p' transform='", 1 }, .{ "scale(1)", 2000 }, .{ "'/></defs>", 1 }, .{ "<use href='#p'/>", many } } },
        .{ .name = "systemLanguage", .pieces = &.{ .{ "<defs><path id='p' systemLanguage='", 1 }, .{ "de,", 5000 }, .{ "'/></defs>", 1 }, .{ "<use href='#p'/>", many } } },
        .{ .name = "switch", .pieces = &.{ .{ "<defs><switch id='p'>", 1 }, .{ "<path systemLanguage='de'/>", 500 }, .{ "</switch></defs>", 1 }, .{ "<use href='#p'/>", many } } },
        .{ .name = "gradientTransform", .pieces = &.{ .{ "<linearGradient id='g' gradientTransform='", 1 }, .{ "scale(1)", 2000 }, .{ "'><stop/><stop offset='1'/></linearGradient>", 1 }, .{ "<rect width='1' height='1' fill='url(#g)'/>", many } } },
        .{ .name = "patternTransform", .pieces = &.{ .{ "<pattern id='g' width='1' height='1' patternTransform='", 1 }, .{ "scale(1)", 2000 }, .{ "'><g/></pattern>", 1 }, .{ "<rect width='1' height='1' fill='url(#g)'/>", many } } },
        .{ .name = "no stops", .pieces = &.{ .{ "<linearGradient id='g'>", 1 }, .{ "<g/>", 500 }, .{ "</linearGradient>", 1 }, .{ "<rect width='1' height='1' fill='url(#g)'/>", many } } },
        .{ .name = "marker", .pieces = &.{ .{ "<marker id='m' orient='", 1 }, .{ " ", 2000 }, .{ "'/><path marker-mid='url(#m)' d='M0 0", 1 }, .{ "h1", many * 2 }, .{ "'/>", 1 } } },
        .{ .name = "clip", .pieces = &.{ .{ "<clipPath id='c' transform='", 1 }, .{ "scale(1)", 2000 }, .{ "'/>", 1 }, .{ "<rect width='1' height='1' clip-path='url(#c)'/>", many } } },
        .{ .name = "mask", .pieces = &.{ .{ "<mask id='c' x='", 1 }, .{ " ", 16_000 }, .{ "'/>", 1 }, .{ "<rect width='1' height='1' mask='url(#c)'/>", many } } },
        .{ .name = "many attributes", .pieces = &.{ .{ "<style>path{x:0;", 1 }, .{ "fill:red;", 1 }, .{ "}</style><defs><path id='p' style='", 1 }, .{ "fill:red;fill-opacity:1;fill-rule:nonzero;stroke:none;stroke-width:1;opacity:1;", 1 }, .{ "'/></defs>", 1 }, .{ "<g><use href='#p'/></g>", 60_000 } } },
    }) |c| {
        const source = try repeated(c.pieces);
        defer gpa.free(source);
        const got: anyerror!Result = end(source);
        const want: anyerror!Result = if (c.parsing) error.TooComplex else .too_complex;
        testing.expectEqual(want, got) catch |e| {
            std.debug.print("{s}\n", .{c.name});
            return e;
        };
    }
}

test "hostile: a search through many attributes is paid for" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, head ++ "<style>");
    for (0..1200) |_| try out.appendSlice(gpa, ".z{fill:red}");
    try out.appendSlice(gpa, "</style>");
    for (0..20) |_| {
        try out.appendSlice(gpa, "<path");
        for (0..1000) |i| try out.print(gpa, " a{d}=''", .{i});
        try out.appendSlice(gpa, "/>");
    }
    try out.appendSlice(gpa, "</svg>");
    try testing.expectError(error.TooComplex, end(out.items));
}

test "hostile: what is not drawn costs nothing to pass" {
    // Text and unknown elements are never looked at, however often their parent is shown.
    const source = try repeated(&.{ .{ "<defs><g id='p'>", 1 }, .{ "x<q/>", 20_000 }, .{ "<g/></g></defs>", 1 }, .{ "<use href='#p'/>", 20_000 } });
    defer gpa.free(source);
    try testing.expectEqual(.drawn, end(source));
    // A long id is looked up where it is given, and not again by each child.
    const long = try repeated(&.{ .{ "<g fill='url(#", 1 }, .{ "a", 1_000_000 }, .{ ")'>", 1 }, .{ "<rect width='1' height='1'/>", 5_000 }, .{ "</g>", 1 } });
    defer gpa.free(long);
    try testing.expectEqual(.drawn, end(long));
    // Above the root there is nothing to inherit from.
    try testing.expectEqual(.drawn, end("<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9' opacity='inherit' overflow='inherit'/>"));
    // Nor is `inherit` followed upwards each time.
    const chain = try repeated(&.{ .{ "<g opacity='inherit' clip-path='inherit' mask='inherit'>", 120 }, .{ "<rect width='1' height='1' opacity='inherit'/>", 10_000 }, .{ "</g>", 120 } });
    defer gpa.free(chain);
    try testing.expectEqual(.drawn, end(chain));
}

test "hostile: a curve and a round join pay for their points, and have no more than fit" {
    const curves = try repeated(&.{ .{ "<path stroke='red' d='M0 0", 1 }, .{ "C9e9 0 0 9e9 9 9", 20_000 }, .{ "'/>", 1 } });
    defer gpa.free(curves);
    try testing.expectEqual(.too_complex, end(curves));
    var s: svg.Svg = try .parse(gpa, curves, .{});
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 100, 100);
    defer surface.deinit(gpa);
    var counted: testing.FailingAllocator = .init(gpa, .{});
    try testing.expectError(error.TooComplex, s.draw(counted.allocator(), surface, .{ .max_work = 1 << 50 }));
    try testing.expect(counted.allocated_bytes < 1 << 30);
    // With little work allowed it ends long before that.
    counted = .init(gpa, .{});
    try testing.expectError(error.TooComplex, s.draw(counted.allocator(), surface, .{ .max_work = 10_000_000 }));
    try testing.expect(counted.allocated_bytes < 32 << 20);
    const joins = try repeated(&.{ .{ "<path stroke='red' stroke-width='1e9' stroke-linejoin='round' d='M0 0", 1 }, .{ "H9H0", 3_000 }, .{ "'/>", 1 } });
    defer gpa.free(joins);
    try testing.expectEqual(.too_complex, end(joins));
}

test "hostile: namespace names are not compared letter by letter for each element" {
    // 24 names of 20 KB that differ in the last letter, in force for 20,000 elements.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9'");
    for (0..24) |i| {
        try out.print(gpa, " xmlns:{c}='", .{@as(u8, @intCast('a' + i))});
        try out.appendNTimes(gpa, 'n', 20_000);
        try out.print(gpa, "{c}'", .{@as(u8, @intCast('a' + i))});
    }
    try out.appendSlice(gpa, ">");
    for (0..20_000) |_| try out.appendSlice(gpa, "<q a:x='' b:x='' c:x='' d:x='' e:x='' f:x='' g:x='' h:x='' i:x='' j:x='' k:x='' l:x='' m:x=''/>");
    try out.appendSlice(gpa, "</svg>");
    // Read letter by letter this is 5 GB; a second is ten times what it takes otherwise.
    const from = std.Io.Clock.awake.now(testing.io);
    var d: xml.Document = try .parse(gpa, out.items, .{}, null);
    d.deinit(gpa);
    try testing.expect(from.untilNow(testing.io, .awake).nanoseconds < 5 * std.time.ns_per_s);
    // Equal names under two prefixes are still one namespace.
    try refused(error.Malformed, "<a xmlns:p='u'><a xmlns:q='u' p:b='' q:b=''/></a>");
}

test "hostile: reading a picture is paid for by the drawing" {
    // Each picture's style sheet costs little, all of them more than there is.
    const e = std.base64.standard.Encoder;
    const inner = try repeated(&.{ .{ "<style>", 1 }, .{ "g g{fill:red}", 200 }, .{ "</style>", 1 }, .{ "<g/>", 200 } });
    defer gpa.free(inner);
    const text = try gpa.alloc(u8, e.calcSize(inner.len));
    defer gpa.free(text);
    const one = try std.mem.concat(gpa, u8, &.{ "<image width='1' height='1' href='data:;base64,", e.encode(text, inner), "'/>" });
    defer gpa.free(one);
    const few = try repeated(&.{.{ one, 2 }});
    defer gpa.free(few);
    try testing.expectEqual(.drawn, end(few));
    const all = try repeated(&.{.{ one, 200 }});
    defer gpa.free(all);
    try testing.expectEqual(.too_complex, end(all));
}

test "hostile: layers are paid for in memory" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    for (0..120) |_| try out.appendSlice(gpa, "<g opacity='.9'>");
    try out.appendSlice(gpa, "<rect width='100' height='100'/>");
    for (0..120) |_| try out.appendSlice(gpa, "</g>");
    try out.appendSlice(gpa, "</svg>");
    var s: svg.Svg = try .parse(gpa, out.items, .{});
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 100, 100);
    defer surface.deinit(gpa);
    try s.draw(gpa, surface, .{});
    try testing.expectError(error.TooComplex, s.draw(gpa, surface, .{ .max_memory = 100 * 40_000 }));
}

test "hostile: pictures inside pictures inside pictures" {
    var inner: []u8 = try gpa.dupe(u8, head ++ "<rect width='100' height='100' fill='red'/></svg>");
    defer gpa.free(inner);
    var seen: usize = 0;
    for (0..6) |_| {
        const e = std.base64.standard.Encoder;
        const text = try gpa.alloc(u8, e.calcSize(inner.len));
        defer gpa.free(text);
        const next = try std.mem.concat(gpa, u8, &.{ head, "<image width='100' height='100' href='data:image/svg+xml;base64,", e.encode(text, inner), "'/></svg>" });
        gpa.free(inner);
        inner = next;
        var s: svg.Svg = try .parse(gpa, inner, .{});
        defer s.deinit(gpa);
        var surface: zr.Surface = try .init(gpa, 100, 100);
        defer surface.deinit(gpa);
        try s.draw(gpa, surface, .{});
        seen += @intFromBool(surface.pixels[5050] != 0);
    }
    try testing.expectEqual(4, seen);
}

test "hostile: a packed picture is paid for before it is unpacked" {
    // One literal, then copies of 258 bytes in 13 bits each: 17 MB from 107 KB, and too much.
    var packed_: std.ArrayList(u8) = .empty;
    defer packed_.deinit(gpa);
    try packed_.appendSlice(gpa, "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03");
    var bits: u64 = 0b011; // the last block, with the fixed code
    var n: u6 = 3;
    for (0..66_000) |i| {
        // Codes are written from their highest bit.
        if (i == 0) {
            bits |= @as(u64, @bitReverse(@as(u8, 0x91))) << n;
            n += 8;
        } else {
            bits |= @as(u64, @bitReverse(@as(u8, 0xC5))) << n;
            n += 13;
        }
        while (n >= 8) : (n -= 8) {
            try packed_.append(gpa, @truncate(bits));
            bits >>= 8;
        }
    }
    const e = std.base64.standard.Encoder;
    const text = try gpa.alloc(u8, e.calcSize(packed_.items.len));
    defer gpa.free(text);
    const source = try repeated(&.{ .{ "<image width='1' height='1' href='data:;base64,", 1 }, .{ e.encode(text, packed_.items), 1 }, .{ "'/>", 1 } });
    defer gpa.free(source);
    try testing.expectEqual(.too_complex, end(source));
}

test "the deepest drawing fits the stack that the README names" {
    const builtin = @import("builtin");
    const Optimize = std.builtin.OptimizeMode;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    for ([_][2][]const u8{
        .{ "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><rect width='9' height='9' opacity='.9' fill='url(#c{n})'/></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
        .{ "<g id='c{d}'><use href='#c{n}'/></g>", "<use href='#c0'/>" },
        .{ "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><text y='9' opacity='.9' fill='url(#c{n})'>a</text></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
        .{ "<g id='c{d}'><filter id='f{d}' x='0' y='0'><feImage href='#c{n}'/></filter><rect width='9' height='9' opacity='.9' filter='url(#f{d})'/></g>", "<use href='#c0'/>" },
    }) |form| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, head ++ "<defs>");
        for (0..200) |i| {
            // `{d}` is the number of the element, `{n}` that of the next.
            var rest = form[0];
            while (std.mem.indexOfScalar(u8, rest, '{')) |at| : (rest = rest[at + 3 ..]) {
                try out.print(gpa, "{s}{d}", .{ rest[0..at], if (rest[at + 1] == 'n') i + 1 else i });
            }
            try out.appendSlice(gpa, rest);
        }
        try out.print(gpa, "</defs>{s}</svg>", .{form[1]});
        const Run = struct {
            source: []const u8,
            fonts: *const svg.Fonts,
            result: anyerror!Result = error.NotRun,
            fn start(r: *@This()) void {
                r.result = endWith(r.source, r.fonts);
            }
        };
        var run: Run = .{ .source = out.items, .fonts = &fonts };
        const t = try std.Thread.spawn(.{ .stack_size = if (builtin.mode == Optimize.Debug) 3 << 20 else 1 << 20 }, Run.start, .{&run});
        t.join();
        try testing.expectEqual(.too_complex, try run.result);
    }
}

test "hostile: pictures without a size, which are measured, count as levels too" {
    var inner: []u8 = try gpa.dupe(u8, "<svg xmlns='http://www.w3.org/2000/svg'><rect width='10' height='10' fill='red'/></svg>");
    defer gpa.free(inner);
    for (0..8) |level| {
        const e = std.base64.standard.Encoder;
        const text = try gpa.alloc(u8, e.calcSize(inner.len));
        defer gpa.free(text);
        const next = try std.mem.concat(gpa, u8, &.{ "<svg xmlns='http://www.w3.org/2000/svg'><image href='data:image/svg+xml;base64,", e.encode(text, inner), "'/></svg>" });
        gpa.free(inner);
        inner = next;
        var s: svg.Svg = try .parse(gpa, inner, .{});
        defer s.deinit(gpa);
        // The innermost picture gives the size until it is too far in.
        try testing.expectEqual(@as(f64, if (level < 4) 10 else 100), s.width);
    }
}

test "nothing outside the document is named: only data URLs are pictures" {
    for ([_][]const u8{ "file:///etc/passwd", "http://127.0.0.1/a.png", "testdata/resvg/a.png", "data:", "data:,", "data:;base64,!!!!", "//x" }) |url| {
        const source = try std.mem.concat(gpa, u8, &.{ head, "<image width='9' height='9' href='", url, "'/></svg>" });
        defer gpa.free(source);
        try testing.expectEqual(.drawn, end(source));
    }
}

test "every failed allocation is survived" {
    const plain = head ++ "<style>rect{opacity:.5}</style><clipPath id='c'><circle r='50'/></clipPath><linearGradient id='g'><stop/><stop offset='1'/></linearGradient>" ++
        "<marker id='m'><rect width='1' height='1'/></marker><pattern id='p' width='.1' height='.1'><rect width='5' height='5'/></pattern><mask id='k'><rect width='50' height='50' fill='#fff'/></mask>" ++
        "<g clip-path='url(#c)' mask='url(#k)'><rect id='r' width='40' height='40' fill='url(#g)' stroke='url(#p)' stroke-dasharray='3 1'/><path d='M0 0Q9 9 20 0' marker-mid='url(#m)' marker-end='url(#m)'/></g><use href='#r'/>" ++
        "<image width='10' height='10' href=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='9' height='9'%3E%3Crect width='9' height='9'/%3E%3C/svg%3E\"/>" ++
        "<text y='30' font-size='20' text-decoration='underline' x='1 9' textLength='30'>a\u{65E5}<tspan font-family='serif'>b</tspan><textPath path='M0 9h9'>c</textPath><tref href='#t'/></text><text id='t'>a</text></svg>";
    const filters = head ++ "<filter id='f'><feGaussianBlur stdDeviation='1' result='a'/><feGaussianBlur stdDeviation='4'/><feMorphology radius='2'/><feBlend in2='a'/><feTile/>" ++
        "<feConvolveMatrix order='2' kernelMatrix='1 1 1 1'/><feComponentTransfer><feFuncR type='table' tableValues='0 1'/></feComponentTransfer><feSpecularLighting><fePointLight z='9'/></feSpecularLighting>" ++
        "<feTurbulence/><feImage href='#p' result='b'/><feMerge><feMergeNode in='SourceGraphic'/><feMergeNode in='a'/><feMergeNode in='b'/></feMerge><feDisplacementMap in2='a' scale='3'/></filter><g id='p'><rect width='9' height='9'/></g>" ++
        "<g transform='rotate(3)'><g filter='url(#f) drop-shadow(1px 1px 3px)'><rect width='40' height='40' fill='red'/></g></g></svg>";
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var dir = try Dir.cwd().openDir(testing.io, "testdata/fonts", .{});
    defer dir.close(testing.io);
    var files: [2][]const u8 = undefined;
    for (&files, [_][]const u8{ "NotoSerif-Regular.ttf", "MPLUS1p-Regular.ttf" }) |*f, name| f.* = try dir.readFileAlloc(testing.io, name, arena.allocator(), .limited(1 << 20));
    const run = struct {
        fn f(a: std.mem.Allocator, source: []const u8, bytes: []const []const u8) !void {
            var fonts: svg.Fonts = .{};
            defer fonts.deinit(a);
            for (bytes) |b| try fonts.add(a, b);
            var s: svg.Svg = try .parse(a, source, .{ .fonts = &fonts });
            defer s.deinit(a);
            var pixels: [40 * 40]u32 = @splat(0);
            try s.draw(a, try .fromSlice(&pixels, 40, 40, 40), .{});
            try testing.expect(pixels[0] != 0);
        }
    }.f;
    // std.testing.checkAllAllocationFailures wants the same count every time, which growing in
    // place does not give.
    for ([_][]const u8{ plain, filters }) |source| {
        var i: usize = 0;
        while (true) : (i += 1) {
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
            const result = run(failing.allocator(), source, &files);
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (!failing.has_induced_failure) {
                try result;
                break;
            }
            try testing.expectError(error.OutOfMemory, result);
        }
        try testing.expect(i > 60);
    }
}

test "coverage at the edge of the surface stays inside it" {
    // The pixels end where a page that cannot be read begins.
    const page = std.heap.pageSize();
    const os = std.posix;
    const map = try os.mmap(null, page * 2, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer os.munmap(map);
    _ = try os.mmap(map.ptr, page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
    const pixels: []align(4) u8 = @alignCast(map[page - 31 * 32 * 4 ..][0 .. 31 * 32 * 4]);
    const surface: zr.Surface = try .fromSlice(@ptrCast(pixels), 32, 31, 32);
    for ([_][]const u8{
        "<rect x='-9' y='-9' width='999' height='999' stroke='red' stroke-width='3'/>",
        "<circle cx='100' cy='100' r='40' fill='url(#g)' opacity='.5'/><linearGradient id='g'><stop/><stop offset='1'/></linearGradient>",
        "<path d='M99.999 99.999L100.001 100.001L0 100z' transform='rotate(.001)'/>",
    }) |body| {
        const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
        defer gpa.free(source);
        var s: svg.Svg = try .parse(gpa, source, .{});
        defer s.deinit(gpa);
        try s.draw(gpa, surface, .{});
    }
}

test "a whole-pixel rectangle covers exactly its pixels, and halves are halves" {
    var s: svg.Svg = try .parse(gpa, "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='4'><path d='M1 1H3V3H1z'/><path d='M4.5 1.5H7V3H4.5z'/></svg>", .{});
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 8, 4);
    defer surface.deinit(gpa);
    try s.draw(gpa, surface, .{});
    const want = [4][8]u8{ .{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{ 0, 255, 255, 0, 64, 128, 128, 0 }, .{ 0, 255, 255, 0, 128, 255, 255, 0 }, .{ 0, 0, 0, 0, 0, 0, 0, 0 } };
    for (want, 0..) |row, y| for (row, 0..) |v, x| try testing.expectEqual(v, zr.color.alpha(surface.pixels[y * 8 + x]));
}

/// Alpha of the pixel at (x, y) of a 100 x 100 document.
fn alphaAt(body: []const u8, x: usize, y: usize) !u8 {
    const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{});
    defer s.deinit(gpa);
    var surface: zr.Surface = try .init(gpa, 100, 100);
    defer surface.deinit(gpa);
    try s.draw(gpa, surface, .{});
    return zr.color.alpha(surface.pixels[y * 100 + x]);
}

test "mask: the luminance of SVG 1.1 14.4, and a region 10 % larger than the box" {
    // 0.2125 R + 0.7154 G + 0.0721 B
    for ([_][]const u8{ "#f00", "#0f0", "#00f" }, [_]u8{ 54, 182, 18 }) |color, want| {
        const body = try std.fmt.allocPrint(gpa, "<mask id='m'><rect width='100' height='100' fill='{s}'/></mask><rect width='100' height='100' mask='url(#m)'/>", .{color});
        defer gpa.free(body);
        try testing.expectEqual(want, try alphaAt(body, 50, 50));
    }
    const wide = "<mask id='m'><rect width='100' height='100' fill='#fff'/></mask><rect x='20' y='20' width='50' height='50' stroke='red' stroke-width='40' mask='url(#m)'/>";
    try testing.expectEqual(255, try alphaAt(wide, 15, 50));
    try testing.expectEqual(0, try alphaAt(wide, 14, 50));
    try testing.expectEqual(255, try alphaAt(wide, 74, 50));
    try testing.expectEqual(0, try alphaAt(wide, 75, 50));
}

// ---- text ---------------------------------------------------------------------------------------

/// Pixels at twice the size, for a document 100 by 100.
fn textPixels(body: []const u8, fonts: ?*const svg.Fonts) ![200 * 200]zr.Pixel {
    const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{ .fonts = fonts });
    defer s.deinit(gpa);
    var pixels: [200 * 200]zr.Pixel = @splat(0);
    try s.draw(gpa, try .fromSlice(&pixels, 200, 200, 200), .{});
    return pixels;
}

fn inkOf(pixels: []const zr.Pixel) usize {
    var n: usize = 0;
    for (pixels) |p| n += @intFromBool(p != 0);
    return n;
}

fn sameText(a: []const u8, b: []const u8, fonts: *const svg.Fonts) !void {
    const x = try textPixels(a, fonts);
    const y = try textPixels(b, fonts);
    try testing.expect(inkOf(&x) > 100);
    var far: usize = 0;
    for (x, y) |p, q| for (@as([4]u8, @bitCast(p)), @as([4]u8, @bitCast(q))) |c, d| {
        far = @max(far, if (c > d) c - d else d - c);
    };
    if (far > 3) {
        std.debug.print("{s}\n{s}\n", .{ a, b });
        return error.Different;
    }
}

test "text: two ways to write the same picture" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    for ([_][2][]const u8{
        // Along a straight path as along a line, also where the path is made of several pieces.
        .{ "<text x='7' y='50' font-size='20'>Some text</text>", "<text font-size='20'><textPath path='M7 50h11l20 0v0h100'>Some text</textPath></text>" },
        .{ "<text x='50' y='50' font-size='20' text-anchor='middle'>Some</text>", "<text font-size='20' text-anchor='middle'><textPath path='M0 50H100' startOffset='50%'>Some</textPath></text>" },
        .{ "<text x='30' y='50' font-size='20'>Some</text>", "<path id='p' d='M10 50h80' pathLength='8'/><text font-size='20'><textPath href='#p' startOffset='2'>Some</textPath></text>" },
        // Positions count characters that are left after white space is taken out.
        .{ "<text y='50' x='5 25 45' font-size='20'>abc</text>", "<text y='50' font-size='20'> <tspan x='5'>a</tspan><tspan x='25'>b</tspan>\n<!-- --><tspan x='45' display='none'>q</tspan><tspan dx='0' x='45'>c</tspan></text>" },
        .{ "<text y='50' x='5' font-size='20'>a b c</text>", "<text y='50' x='5' font-size='20'>  a \n <tspan> b </tspan> c </text>" },
        // Relative weights, and the shorthand.
        .{ "<text y='50' font-size='20' font-family='Noto Sans' font-weight='400'>Some</text>", "<g font-weight='300' font-size='20' font-family='Noto Sans'><text y='50' font-weight='bolder'>Some</text></g>" },
        .{ "<text y='50' font-size='20' font-family='Noto Sans' font-weight='700'>Some</text>", "<g font-weight='900'><text y='50' style='font:20px Noto Sans'><tspan font-weight='bolder'>Some</tspan></text></g>" },
        // Lines have the paint of the element that asks for them.
        .{ "<text y='50' font-size='20' fill='red' text-decoration='underline'><tspan fill='none'>Some</tspan></text>", "<text y='50' font-size='20' fill='none'><tspan fill='red' text-decoration='underline'><tspan fill='none'>Some</tspan></tspan></text>" },
        // Pictures inside have the same fonts.
        .{ "<text y='50' font-size='20'>Some</text>", "<image width='100' height='100' href=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='100' height='100'%3E%3Ctext y='50' font-size='20'%3ESome%3C/text%3E%3C/svg%3E\"/>" },
        .{ "<text y='50' font-size='20' text-decoration='underline'>Some</text>", "<g text-decoration='underline'><text y='50' font-size='20'><tspan text-decoration='none'>Some</tspan></text></g>" },
        .{ "<text y='50' font-size='20'>Some text</text>", "<text y='50' font-size='20'><tref href='#t'/></text><defs><text id='t'>Some <tspan>text</tspan></text></defs>" },
        // A family that is not there, a general one, and names in quotes or in other letters.
        .{ "<text y='50' font-size='20' font-family='serif'>Some</text>", "<text y='50' font-size='20' font-family='Nowhere, \"noto SERIF\", Noto Sans'>Some</text>" },
        // A ligature belongs to the element of its first letter.
        .{ "<text y='50' font-size='30' font-family='Amiri'>fia</text>", "<text y='50' font-size='30' font-family='Amiri'>f<tspan font-size='60' fill='none'>i</tspan>a</text>" },
        // dx and dy keep their directions in vertical text.
        .{ "<text x='41' y='17' font-size='20' writing-mode='tb'>ab</text>", "<text x='50' y='10' dx='-9' dy='7' font-size='20' writing-mode='tb'>ab</text>" },
        // What is hidden takes its place; what is not displayed does not.
        .{ "<text y='50' font-size='20' x='30'>b</text>", "<text y='50' font-size='20' x='30'><tspan display='none'>aa</tspan>b<tspan visibility='hidden'>b</tspan></text>" },
    }) |pair| try sameText(pair[0], pair[1], &fonts);
}

test "text: without fonts there is none, and a letter in no font is a box" {
    try testing.expectEqual(0, inkOf(&try textPixels("<text y='50' font-size='20'>Some</text>", null)));
    const no_fonts: svg.Fonts = .{};
    try testing.expectEqual(0, inkOf(&try textPixels("<text y='50' font-size='20'>Some</text>", &no_fonts)));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    try testing.expect(inkOf(&try textPixels("<text y='50' font-size='20'>\u{13A0}</text>", &fonts)) > 50);
}

test "text: a letter comes from another font that shares a trait with the first" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    // Only M PLUS 1p has it, which is not bold, but as upright and as wide.
    try sameText("<text y='50' font-size='40' font-family='Noto Sans' font-weight='bold'>\u{65E5}</text>", "<text y='50' font-size='40' font-family='M PLUS 1p'>\u{65E5}</text>", &fonts);
}

test "hostile: text is paid for, and limited in length" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    const Case = struct { []const u8, []const u8, []const u8, usize, Result };
    for ([_]Case{
        .{ "letters", "a", "", 300_000, .too_complex },
        .{ "each at its own place", "<tspan x='1'>a</tspan>", "", 20_000, .too_complex },
        .{ "empty parts", "<tspan/>", "", 60_000, .too_complex },
        .{ "parts in parts", "<tspan>", "</tspan>", 400, .too_complex },
        .{ "two fonts by turns", "a<tspan font-family='serif'>a</tspan>", "", 20_000, .too_complex },
        .{ "letters from another font", "\u{65E5}a", "", 40_000, .too_complex },
        .{ "marks on one letter", "\u{301}", "", 40_000, .too_complex },
        .{ "directions by turns", "a\u{645}", "", 40_000, .too_complex },
        .{ "a little of it", "a\u{645}<tspan dx='1'>b</tspan>", "", 20, .drawn },
    }) |c| {
        const source = try repeated(&.{ .{ head ++ "<text y='9'>", 1 }, .{ c[1], c[3] }, .{ c[2], c[3] }, .{ "</text></svg>", 1 } });
        defer gpa.free(source);
        // Such depth is refused by the reader unless it is told otherwise.
        const got = try endWith(source, &fonts);
        testing.expectEqual(c[4], got) catch |e| {
            std.debug.print("{s}\n", .{c[0]});
            return e;
        };
    }
}

test "hostile: one text has at most 262,144 characters, whatever is allowed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    const source = try repeated(&.{ .{ head ++ "<text>", 1 }, .{ " a", (1 << 17) + 2 }, .{ "</text></svg>", 1 } });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{ .fonts = &fonts });
    defer s.deinit(gpa);
    var pixels: [1]zr.Pixel = .{0};
    try testing.expectError(error.TooComplex, s.draw(gpa, try .fromSlice(&pixels, 1, 1, 1), .{ .max_work = 1 << 50, .max_memory = 1 << 40 }));
}

test "hostile: shaping is paid for where no glyph is left to draw, and glyphs where none is seen" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    for ([_]struct { []const u8, []const u8, usize, u64 }{
        .{ "<text letter-spacing='-1e9'>", " a", 25_000, 35_000_000 },
        .{ "<text y='-1000'>", ".", 5_000, 17_000_000 },
    }) |c| {
        const source = try repeated(&.{ .{ head, 1 }, .{ c[0], 1 }, .{ c[1], c[2] }, .{ "</text></svg>", 1 } });
        defer gpa.free(source);
        var s: svg.Svg = try .parse(gpa, source, .{ .fonts = &fonts });
        defer s.deinit(gpa);
        var pixels: [1]zr.Pixel = .{0};
        try testing.expectError(error.TooComplex, s.draw(gpa, try .fromSlice(&pixels, 1, 1, 1), .{ .max_work = c[3] }));
    }
}

test "hostile: text that measures nothing, or more than anything" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fonts = try testFonts(&arena);
    for ([_][]const u8{
        "<text font-size='0'>a</text>",
        "<text font-size='1e30' y='1e30'>a</text>",
        "<text x='1e999 -1e30' dx='1e30 1e30 1e30' rotate='1e30'>abc</text>",
        "<text letter-spacing='-1e30' word-spacing='1e30'>a b c</text>",
        "<text textLength='1e30' lengthAdjust='spacingAndGlyphs'>abc</text>",
        "<text textLength='0' lengthAdjust='spacingAndGlyphs'>abc</text>",
        "<text textLength='-1'>abc</text>",
        "<text><textPath path='M0 0'>a</textPath><textPath path='M0 0L0 0z'>a</textPath><textPath path='M1e30 0L-1e30 0'>a</textPath></text>",
        "<text><textPath href='#a' startOffset='1e30'>a</textPath></text><path id='a' d='M0 0h9' pathLength='0'/>",
        "<text id='a'><tref href='#a'/><textPath href='#a'>b</textPath></text>",
        "<text id='a' fill='url(#p)' clip-path='url(#c)'>a</text><pattern id='p' width='9' height='9'><use href='#a'/></pattern><clipPath id='c'><use href='#a'/></clipPath>",
        "<text writing-mode='tb' baseline-shift='1e30' font-size='9'>a<tspan baseline-shift='1e30'>\u{65E5}</tspan></text>",
        "<text xml:space='preserve'> <tspan> </tspan> </text><text> <tspan> </tspan> </text><text/>",
        "<text>\u{200D}\u{FE0F}\u{202E}\u{2067}\u{E0001}</text>",
    }) |body| {
        const source = try std.mem.concat(gpa, u8, &.{ head, body, "</svg>" });
        defer gpa.free(source);
        _ = try endWith(source, &fonts);
    }
}

// ---- filters ------------------------------------------------------------------------------------

test "filters: a part looks as it does in the whole" {
    const io = testing.io;
    var dir = try Dir.cwd().openDir(io, "testdata/resvg/filters", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    const all = 200;
    const part = 50;
    var count: usize = 0;
    var failed: usize = 0;
    while (try walker.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.path, ".svg")) continue;
        // A tile is as many whole pixels as it touches, and turned it touches others.
        if (std.mem.eql(u8, e.path, "feTile/complex-transform.svg")) continue;
        const source = try dir.readFileAlloc(io, e.path, gpa, .limited(1 << 20));
        defer gpa.free(source);
        var s: svg.Svg = try .parse(gpa, source, .{});
        defer s.deinit(gpa);
        const k = all / s.width;
        var whole: [all * all]zr.Pixel = @splat(0);
        try s.draw(gpa, try .fromSlice(&whole, all, all, all), .{ .matrix = .scale(k, k) });
        for ([_]usize{ 20, 75, 130 }) |x0| for ([_]usize{ 20, 75, 130 }) |y0| {
            var seen: [part * part]zr.Pixel = @splat(0);
            try s.draw(gpa, try .fromSlice(&seen, part, part, part), .{ .matrix = svg.Matrix.translate(-@as(f64, @floatFromInt(x0)), -@as(f64, @floatFromInt(y0))).mul(.scale(k, k)) });
            var far: u8 = 0;
            for (seen, 0..) |p, i| {
                const q = whole[(y0 + i / part) * all + x0 + i % part];
                for (@as([4]u8, @bitCast(p)), @as([4]u8, @bitCast(q))) |a, b| far = @max(far, if (a > b) a - b else b - a);
            }
            // Turned, the pixels of the filter lie elsewhere between those of the canvas.
            if (far > @as(u8, if (std.mem.indexOf(u8, e.path, "complex-transform") != null) 40 else 3)) {
                std.debug.print("{s} at {d}, {d}: {d}\n", .{ e.path, x0, y0, far });
                failed += 1;
            }
        };
        count += 1;
    }
    try testing.expect(count > 100);
    try testing.expectEqual(0, failed);
}

/// The middle of a drawing 100 by 100 of a rectangle with the filter `body`, from 30 to 70.
fn filteredMiddle(body: []const u8, at: [2]usize) !zr.Pixel {
    const source = try std.mem.concat(gpa, u8, &.{ head, "<filter id='f' x='0' y='0' width='100' height='100' filterUnits='userSpaceOnUse' color-interpolation-filters='sRGB'>", body, "</filter><rect x='30' y='30' width='40' height='40' fill='#c08040' filter='url(#f)'/></svg>" });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{});
    defer s.deinit(gpa);
    var pixels: [100 * 100]zr.Pixel = @splat(0);
    try s.draw(gpa, try .fromSlice(&pixels, 100, 100, 100), .{});
    return pixels[at[1] * 100 + at[0]];
}

test "filters: values worked out from Filter Effects 1" {
    const middle = [2]usize{ 50, 50 };
    for ([_]struct { []const u8, [2]usize, zr.Pixel }{
        .{ "<feOffset dx='-20' dy='10'/>", .{ 12, 78 }, 0xFFC08040 },
        .{ "<feOffset dx='-20' dy='10'/>", .{ 55, 50 }, 0 },
        // 5: a filter without primitives shows nothing.
        .{ "", middle, 0 },
        // 9.6: rows times (R G B A 1), clamped, and 9.6's luminance of 0.2126 R + 0.7152 G + 0.0722 B.
        .{ "<feColorMatrix values='0 1 0 0 0  0 0 1 0 0  1 0 0 0 0  0 0 0 1 0'/>", middle, 0xFF8040C0 },
        .{ "<feColorMatrix type='luminanceToAlpha'/>", middle, 0x89000000 },
        // On colours that alpha is not multiplied into: half of red, at half.
        .{ "<feFlood flood-color='red' flood-opacity='.5'/><feColorMatrix values='.5 0 0 0 0  0 1 0 0 0  0 0 1 0 0  0 0 0 1 0'/>", middle, 0x80400000 },
        // 9.7: v = C' + (C - k/n) * n * (next - this); steps; slope and intercept; gamma.
        .{ "<feComponentTransfer><feFuncG type='table' tableValues='0 1 0'/></feComponentTransfer>", middle, 0xFFC0FE40 },
        .{ "<feComponentTransfer><feFuncB type='table' tableValues='0 1 0'/></feComponentTransfer>", middle, 0xFFC08080 },
        .{ "<feComponentTransfer><feFuncR type='discrete' tableValues='0 .2 1 .4'/></feComponentTransfer>", middle, 0xFF668040 },
        .{ "<feComponentTransfer><feFuncB type='linear' slope='2' intercept='.1'/></feComponentTransfer>", middle, 0xFFC0809A },
        .{ "<feComponentTransfer><feFuncR type='gamma' amplitude='.5' exponent='2'/></feComponentTransfer>", middle, 0xFF488040 },
        // 9.8: k1 i1 i2 + k2 i1 + k3 i2 + k4.
        .{ "<feFlood flood-color='#408020' result='b'/><feComposite in='SourceGraphic' in2='b' operator='arithmetic' k1='1' k2='.25' k3='.5'/>", middle, 0xFF80A028 },
        .{ "<feFlood flood-color='#fff' x='50' width='50' result='b'/><feComposite in='SourceGraphic' in2='b' operator='out'/>", .{ 45, 50 }, 0xFFC08040 },
        .{ "<feFlood flood-color='#fff' x='50' width='50' result='b'/><feComposite in='SourceGraphic' in2='b' operator='out'/>", .{ 55, 50 }, 0 },
        .{ "<feFlood flood-color='#fff' result='b'/><feComposite in='SourceGraphic' in2='b' operator='atop'/>", .{ 10, 10 }, 0xFFFFFFFF },
        // 9.9: the kernel is turned by half a turn: its first weight takes the pixel to the lower right.
        .{ "<feConvolveMatrix order='3' kernelMatrix='1 0 0 0 0 0 0 0 0'/>", .{ 29, 29 }, 0xFFC08040 },
        .{ "<feConvolveMatrix order='3' kernelMatrix='1 0 0 0 0 0 0 0 0'/>", .{ 69, 50 }, 0 },
        .{ "<feConvolveMatrix order='3' kernelMatrix='1 0 0 0 0 0 0 0 0'/>", .{ 28, 29 }, 0 },
        // The target is the first pixel of the kernel, not the middle one.
        .{ "<feConvolveMatrix order='3' targetX='0' targetY='0' kernelMatrix='1 0 0 0 0 0 0 0 0'/>", .{ 28, 28 }, 0xFFC08040 },
        .{ "<feConvolveMatrix order='3' targetX='0' targetY='0' kernelMatrix='1 0 0 0 0 0 0 0 0'/>", .{ 27, 28 }, 0 },
        // 9.11: P'(x, y) = P(x + scale (XC - .5), y + scale (YC - .5)).
        .{ "<feFlood flood-color='#f00' result='m'/><feDisplacementMap in='SourceGraphic' in2='m' scale='40' xChannelSelector='R' yChannelSelector='R'/>", .{ 12, 12 }, 0xFFC08040 },
        .{ "<feFlood flood-color='#f00' result='m'/><feDisplacementMap in='SourceGraphic' in2='m' scale='40' xChannelSelector='R' yChannelSelector='R'/>", .{ 55, 45 }, 0 },
        // 9.17: a radius of 3 moves an edge by 3.
        .{ "<feMorphology operator='dilate' radius='3 1'/>", .{ 27, 29 }, 0xFFC08040 },
        .{ "<feMorphology operator='dilate' radius='3 1'/>", .{ 26, 50 }, 0 },
        .{ "<feMorphology radius='3'/>", .{ 32, 50 }, 0 },
        .{ "<feMorphology radius='3'/>", .{ 33, 50 }, 0xFFC08040 },
        // 9.10: a flat surface lit from 30 degrees above has kd N.L = sin 30.
        .{ "<feDiffuseLighting lighting-color='#80ff40'><feDistantLight elevation='30'/></feDiffuseLighting>", middle, 0xFF408020 },
        // At the upper edge of the region the row above does not count: it is flat there.
        .{ "<feDiffuseLighting y='30' height='40' lighting-color='#80ff40'><feDistantLight elevation='30'/></feDiffuseLighting>", .{ 50, 30 }, 0xFF408020 },
        // 9.19: N.H = cos 30 for a light 60 degrees off the eye; squared, 3/4.
        .{ "<feSpecularLighting specularExponent='2' lighting-color='#fff'><feDistantLight elevation='30'/></feSpecularLighting>", middle, 0xBFBFBFBF },
        // 9.20: a tile of 10 by 10 from (30, 30) with its left half filled.
        .{ "<feFlood x='30' y='30' width='5' height='10' flood-color='#c08040' result='a'/><feOffset x='30' y='30' width='10' height='10'/><feTile/>", .{ 93, 8 }, 0xFFC08040 },
        .{ "<feFlood x='30' y='30' width='5' height='10' flood-color='#c08040' result='a'/><feOffset x='30' y='30' width='10' height='10'/><feTile/>", .{ 97, 8 }, 0 },
        .{ "<feFlood flood-color='red' flood-opacity='.5' result='a'/><feMerge><feMergeNode in='a'/><feMergeNode in='SourceGraphic'/></feMerge>", .{ 10, 10 }, 0x80800000 },
        // In linear light, half of white is 188.
        .{ "<feFlood flood-color='#fff' result='w'/><feComposite in2='w' in='w' operator='arithmetic' k2='.5' k4='0' color-interpolation-filters='linearRGB' result='h'/><feColorMatrix color-interpolation-filters='sRGB' values='1 0 0 0 0 0 1 0 0 0 0 0 1 0 0 0 0 0 0 1'/>", middle, 0xFFFFFFFF },
        .{ "<feFlood flood-color='#fff' result='w'/><feColorMatrix color-interpolation-filters='linearRGB' values='.5 0 0 0 0 0 .5 0 0 0 0 0 .5 0 0 0 0 0 1 0'/>", middle, 0xFFBCBCBC },
    }) |c| {
        const got = try filteredMiddle(c[0], c[1]);
        for (@as([4]u8, @bitCast(got)), @as([4]u8, @bitCast(c[2]))) |a, b| if ((if (a > b) a - b else b - a) > 1) {
            std.debug.print("{s}: {x}, not {x}\n", .{ c[0], got, c[2] });
            return error.Different;
        };
    }
}

test "hostile: filters are bounded by the canvas, whatever their region and radius" {
    const big = "<filter id='f' x='-1e9' y='-1e9' width='2e9' height='2e9' filterUnits='userSpaceOnUse' primitiveUnits='userSpaceOnUse'>";
    for ([_][]const u8{
        "<feGaussianBlur stdDeviation='1e30'/>",
        "<feMorphology radius='1e30'/>",
        "<feMorphology operator='dilate' radius='1e30 1'/>",
        "<feOffset dx='1e30' dy='-1e30'/>",
        "<feDropShadow dx='-1e30' stdDeviation='1e30'/>",
        "<feDisplacementMap in2='SourceGraphic' scale='-1e30'/>",
        "<feTurbulence baseFrequency='1e30' numOctaves='1e30' seed='1e30' stitchTiles='stitch'/>",
        "<feTurbulence baseFrequency='1e-30' numOctaves='3' seed='-1e30' stitchTiles='stitch'/>",
        "<feTile/><feTile x='-1e9' width='1e9'/><feTile x='3' width='1e-9'/>",
        "<feConvolveMatrix order='3' edgeMode='wrap' bias='1e30' divisor='1e-30' kernelMatrix='1 1 1 1 -1e30 1 1 1 1'/>",
        "<feSpecularLighting surfaceScale='1e30' specularExponent='1e30'><feSpotLight x='1e30' z='-1e30' limitingConeAngle='1e30'/></feSpecularLighting>",
        "<feDiffuseLighting><fePointLight/></feDiffuseLighting>",
        "<feOffset dx='2e8' result='a'/><feOffset in='SourceGraphic' dx='-2e8'/><feBlend in2='a'/>",
        "<feImage href='#f'/><feBlend in='SourceAlpha' in2='nowhere'/>",
    }) |body| {
        const source = try std.mem.concat(gpa, u8, &.{ head, big, body, "</filter><rect width='1e9' height='1e9' x='-3e8' fill='red' filter='url(#f)'/></svg>" });
        defer gpa.free(source);
        var s: svg.Svg = try .parse(gpa, source, .{});
        defer s.deinit(gpa);
        var pixels: [20 * 20]zr.Pixel = @splat(0);
        // No more is looked at than five by five canvases, of four bytes a pixel.
        const canvases = 25 * 20 * 20 * 4;
        s.draw(gpa, try .fromSlice(&pixels, 20, 20, 20), .{ .max_memory = 6 * canvases, .max_work = 60_000_000 }) catch |e| {
            std.debug.print("{s}: {t}\n", .{ body, e });
            return e;
        };
    }
}

test "hostile: the steps of filters are paid for before anything is allocated" {
    const Case = struct { []const u8, []const u8, usize, []const u8, []const u8 };
    const plain = "<rect width='100' height='100' fill='red' filter='url(#f)'/>";
    for ([_]Case{
        .{ "small blurs", "<feGaussianBlur stdDeviation='1.9'/>", 1_000, "", plain },
        .{ "large blurs", "<feGaussianBlur stdDeviation='90'/>", 1_000, "", plain },
        .{ "windows", "<feMorphology radius='90'/>", 2_000, "", plain },
        .{ "tiles", "<feTile/>", 2_000, "", plain },
        .{ "octaves", "<feTurbulence baseFrequency='.1' numOctaves='99' result='t'/><feBlend in='t' in2='b' result='b'/>", 100, "", plain },
        .{ "pictures", "<feImage href='#g' result='t'/><feBlend in='t' in2='b' result='b'/>", 500, "<defs><g id='g'><rect width='100' height='100'/><rect width='100' height='100'/></g></defs>", plain },
        .{ "layers in one", "<feMergeNode in='SourceGraphic'/>", 3_000, "", plain },
        .{ "lights", "<feSpecularLighting specularExponent='9'><feSpotLight z='9'/></feSpecularLighting>", 200, "", plain },
        .{ "blending", "<feBlend mode='hue' in2='SourceGraphic'/>", 1_000, "", plain },
        .{ "matrices", "<feColorMatrix type='saturate' values='.9'/>", 1_000, "", plain },
        .{ "moved pixels", "<feDisplacementMap in2='SourceGraphic' scale='9'/>", 1_000, "", plain },
    }) |c| {
        const merge = std.mem.startsWith(u8, c[1], "<feMergeNode");
        const source = try repeated(&.{ .{ head ++ "<filter id='f'>", 1 }, .{ if (merge) "<feMerge>" else "", 1 }, .{ c[1], c[2] }, .{ if (merge) "</feMerge>" else "", 1 }, .{ "</filter>", 1 }, .{ c[3], 1 }, .{ c[4], 1 }, .{ "</svg>", 1 } });
        defer gpa.free(source);
        testing.expectEqual(.too_complex, end(source)) catch |e| {
            std.debug.print("{s}\n", .{c[0]});
            return e;
        };
    }
    // One step alone is refused without having been begun.
    const weights = try repeated(&.{ .{ head ++ "<filter id='f'><feConvolveMatrix order='200' kernelMatrix='", 1 }, .{ "1 ", 40_000 }, .{ "'/></filter>" ++ plain ++ "</svg>", 1 } });
    defer gpa.free(weights);
    for ([_][]const u8{ weights, head ++ "<filter id='f'><feTurbulence baseFrequency='.1' numOctaves='99'/></filter>" ++ plain ++ "</svg>" }) |source| {
        var s: svg.Svg = try .parse(gpa, source, .{});
        defer s.deinit(gpa);
        var pixels: [100 * 100]zr.Pixel = @splat(0);
        const start = std.Io.Clock.awake.now(testing.io);
        try testing.expectError(error.TooComplex, s.draw(gpa, try .fromSlice(&pixels, 100, 100, 100), .{ .max_work = 10_000_000 }));
        try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < std.time.ns_per_s);
    }
}

test "filters: noise that is stitched goes on without a seam" {
    for ([_]bool{ false, true }) |stitched| {
        const source = try std.mem.concat(gpa, u8, &.{ head, "<filter id='f' x='0' y='0' width='100' height='100' filterUnits='userSpaceOnUse' color-interpolation-filters='sRGB'><feTurbulence type='fractalNoise' baseFrequency='.034 .027' stitchTiles='", if (stitched) "stitch" else "noStitch", "'/></filter><rect width='100' height='100' filter='url(#f)'/></svg>" });
        defer gpa.free(source);
        var s: svg.Svg = try .parse(gpa, source, .{});
        defer s.deinit(gpa);
        var pixels: [100 * 100]zr.Pixel = @splat(0);
        try s.draw(gpa, try .fromSlice(&pixels, 100, 100, 100), .{});
        // Alpha of the last column against the first, and of the last row against the first.
        var most: u32 = 0;
        for (0..100) |i| for ([2][2]usize{ .{ i * 100, i * 100 + 99 }, .{ i, 9900 + i } }) |k| {
            const a = zr.color.alpha(pixels[k[0]]);
            const b = zr.color.alpha(pixels[k[1]]);
            most = @max(most, if (a > b) a - b else b - a);
        };
        if (stitched) try testing.expect(most < 20) else try testing.expect(most > 40);
    }
}

test "filters: one that shows what it is on is left out there" {
    const got = try filteredMiddle("<feImage href='#g'/></filter><g id='g'><rect width='100' height='100' fill='#204060' filter='url(#f)'/></g><filter id='unused'>", .{ 50, 50 });
    try testing.expectEqual(0xFF204060, got);
}

test "hostile: what a filter is made of is paid for each time it is used" {
    for ([_]struct { []const u8, usize, []const u8, []const u8, usize }{
        .{ "<feOffset/>", 300, "", "<rect width='1' height='1' filter='url(#f)'/>", 1_000 },
        .{ "<feMerge><feMergeNode/><feMergeNode/><feMergeNode/></feMerge>", 100, "", "<rect width='1' height='1' filter='url(#f)'/>", 1_000 },
        // Read, but not needed for the last.
        .{ "<feOffset/>", 1_000, "<feFlood/>", "<rect width='1' height='1' filter='url(#f)'/>", 1_000 },
        .{ "<feFuncR type='gamma'/>", 100, "</feComponentTransfer>", "<rect width='1' height='1' filter='url(#f)'/>", 1_000 },
        .{ "<feOffset/>", 1, "", "<rect width='1' height='1' filter='url(#f) url(#f) url(#f) url(#f)'/>", 10_000 },
    }) |c| {
        const inside = std.mem.startsWith(u8, c[0], "<feFunc");
        const source = try repeated(&.{ .{ head ++ "<filter id='f'>", 1 }, .{ if (inside) "<feComponentTransfer>" else "", 1 }, .{ c[0], c[1] }, .{ c[2], 1 }, .{ "</filter>", 1 }, .{ c[3], c[4] }, .{ "</svg>", 1 } });
        defer gpa.free(source);
        testing.expectEqual(.too_complex, end(source)) catch |e| {
            std.debug.print("{s} {s}\n", .{ c[0], c[3] });
            return e;
        };
    }
    // Functions on something without an area do nothing else than being read.
    const functions = try repeated(&.{ .{ head ++ "<path id='p' d='M0 0h1' filter='", 1 }, .{ "blur() ", 100 }, .{ "'/>", 1 }, .{ "<use href='#p'/>", 1_000 }, .{ "</svg>", 1 } });
    defer gpa.free(functions);
    try testing.expectEqual(.too_complex, end(functions));
    // Each level is measured once from every level above it, not twice from the next.
    const nested = try repeated(&.{ .{ head ++ "<filter id='f'><feOffset/></filter>", 1 }, .{ "<g transform='rotate(9)' filter='url(#f)'>", 60 }, .{ "<path d='M0 0h1v1'/>", 1 }, .{ "</g>", 60 }, .{ "</svg>", 1 } });
    defer gpa.free(nested);
    try testing.expectEqual(.drawn, end(nested));
    // A plan of very many steps takes from the same memory as the layers do.
    const source = try repeated(&.{ .{ head ++ "<filter id='f'>", 1 }, .{ "<feOffset/>", 20_000 }, .{ "</filter><rect width='1' height='1' filter='url(#f)'/></svg>", 1 } });
    defer gpa.free(source);
    var s: svg.Svg = try .parse(gpa, source, .{});
    defer s.deinit(gpa);
    var pixels: [1]zr.Pixel = .{0};
    try testing.expectError(error.TooComplex, s.draw(gpa, try .fromSlice(&pixels, 1, 1, 1), .{ .max_memory = 1 << 20 }));
    try s.draw(gpa, try .fromSlice(&pixels, 1, 1, 1), .{});
}
