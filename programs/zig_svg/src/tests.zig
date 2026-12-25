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

test "resvg: stored files look like its pictures" {
    const io = testing.io;
    var dir = try Dir.cwd().openDir(io, "testdata/resvg", .{ .iterate = true });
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
        const r = compare.run(gpa, source, png) catch |err| {
            std.debug.print("{s}: {t}\n", .{ e.path, err });
            failed += 1;
            continue;
        };
        if (r.different > compare.allowed) {
            std.debug.print("{s}: {d} pixels differ\n", .{ e.path, r.different });
            failed += 1;
        }
    }
    try testing.expect(count >= 200);
    try testing.expectEqual(0, failed);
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
    var s: svg.Svg = try .parse(gpa, source, .{ .max_work = 20_000_000 });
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
    const chain = try repeated(&.{ .{ "<g opacity='inherit' clip-path='inherit' mask='inherit'>", 180 }, .{ "<rect width='1' height='1' opacity='inherit'/>", 10_000 }, .{ "</g>", 180 } });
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
    try testing.expectError(error.TooComplex, s.draw(counted.allocator(), surface, .{ .max_work = 2_000_000 }));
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
    for (0..150) |_| try out.appendSlice(gpa, "<g opacity='.9'>");
    try out.appendSlice(gpa, "<rect width='100' height='100'/>");
    for (0..150) |_| try out.appendSlice(gpa, "</g>");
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
    for ([_][2][]const u8{
        .{ "<pattern id='c{d}' width='9' height='9' patternUnits='userSpaceOnUse'><rect width='9' height='9' opacity='.9' fill='url(#c{d})'/></pattern>", "<rect width='9' height='9' fill='url(#c0)'/>" },
        .{ "<g id='c{d}'><use href='#c{d}'/></g>", "<use href='#c0'/>" },
    }) |form| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, head ++ "<defs>");
        for (0..200) |i| {
            var parts = std.mem.splitSequence(u8, form[0], "{d}");
            try out.print(gpa, "{s}{d}{s}{d}{s}", .{ parts.next().?, i, parts.next().?, i + 1, parts.next().? });
        }
        try out.print(gpa, "</defs>{s}</svg>", .{form[1]});
        const Run = struct {
            source: []const u8,
            result: anyerror!Result = error.NotRun,
            fn start(r: *@This()) void {
                r.result = end(r.source);
            }
        };
        var run: Run = .{ .source = out.items };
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
    const source = head ++ "<style>rect{opacity:.5}</style><clipPath id='c'><circle r='50'/></clipPath><linearGradient id='g'><stop/><stop offset='1'/></linearGradient>" ++
        "<marker id='m'><rect width='1' height='1'/></marker><pattern id='p' width='.1' height='.1'><rect width='5' height='5'/></pattern><mask id='k'><rect width='50' height='50' fill='#fff'/></mask>" ++
        "<g clip-path='url(#c)' mask='url(#k)'><rect id='r' width='40' height='40' fill='url(#g)' stroke='url(#p)' stroke-dasharray='3 1'/><path d='M0 0Q9 9 20 0' marker-mid='url(#m)' marker-end='url(#m)'/></g><use href='#r'/>" ++
        "<image width='10' height='10' href=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='9' height='9'%3E%3Crect width='9' height='9'/%3E%3C/svg%3E\"/></svg>";
    const run = struct {
        fn f(a: std.mem.Allocator) !void {
            var s: svg.Svg = try .parse(a, source, .{});
            defer s.deinit(a);
            var pixels: [40 * 40]u32 = @splat(0);
            try s.draw(a, try .fromSlice(&pixels, 40, 40, 40), .{});
            try testing.expect(pixels[0] != 0);
        }
    }.f;
    // std.testing.checkAllAllocationFailures wants the same count every time, which growing in
    // place does not give.
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        const result = run(failing.allocator());
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) {
            try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(i > 100);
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
