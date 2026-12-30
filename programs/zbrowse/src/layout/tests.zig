//! Layout checked against positions worked out by hand from the CSS rules. Text uses the
//! monospace font, whose advance is exactly 0.6 em.

const std = @import("std");
const testing = std.testing;
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const sheet = @import("../css/sheet.zig");
const css = @import("../css/style.zig");
const box = @import("box.zig");
const flow = @import("flow.zig");
const Fonts = @import("../text.zig").Fonts;

const Page = struct {
    arena: std.heap.ArenaAllocator,
    fonts: *Fonts,
    doc: dom.Document = undefined,
    tree: box.Tree = undefined,
    height: f32 = 0,

    /// `reset` zeroes the body's margin and sets 10 px monospace (6 px a character) with
    /// 20 px lines.
    fn init(html: []const u8, style: []const u8, width: f32) !*Page {
        const p = try testing.allocator.create(Page);
        p.* = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator), .fonts = try Fonts.init(testing.allocator) };
        const a = p.arena.allocator();
        const full = try std.mem.concat(a, u8, &.{ "<!doctype html>", html });
        p.doc = try parser.parse(a, testing.allocator, full, .{});
        var rules = sheet.Rules.init(a, testing.allocator, .{ .width = width, .height = 600 });
        defer rules.deinit();
        try rules.add("body { margin: 0; font: 10px/20px 'x mono' }", sheet.unlayered, false);
        try rules.add(style, sheet.unlayered, false);
        const styles = try css.compute(a, testing.allocator, &p.doc, &rules, &.{}, false, null, &css.no_sizes);
        p.tree = try box.build(a, &p.doc, &styles, .empty);
        p.height = try flow.run(&p.tree, testing.allocator, &p.doc, p.fonts, .{ .width = width, .height = 600 });
        return p;
    }

    fn deinit(p: *Page) void {
        p.fonts.deinit();
        p.arena.deinit();
        testing.allocator.destroy(p);
    }

    fn find(p: *Page, id: []const u8) box.BoxId {
        for (p.tree.boxes.items, 0..) |b, i| {
            if (b.node == dom.none or b.kind == .text) continue;
            if (p.doc.attr(b.node, "id")) |v| if (std.mem.eql(u8, v, id)) return @intCast(i);
        }
        unreachable;
    }

    /// x, y, width and height of an element's border box on the page.
    fn rect(p: *Page, id: []const u8) [4]f32 {
        const b = p.find(id);
        var x: f32 = 0;
        var y: f32 = 0;
        var at = b;
        while (at != box.none) {
            const n = p.tree.get(at);
            x += n.x;
            y += n.y;
            at = n.parent;
            while (at != box.none and p.tree.get(at).kind == .@"inline") at = p.tree.get(at).parent;
        }
        return .{ x, y, p.tree.get(b).w, p.tree.get(b).h };
    }

    fn expect(p: *Page, id: []const u8, want: [4]f32) !void {
        const got = p.rect(id);
        for (want, got) |w, g| if (@abs(w - g) > 0.05) {
            std.debug.print("#{s}: want {any}, got {any}\n", .{ id, want, got });
            return error.WrongPlace;
        };
    }

    /// The lines of an element, as their text.
    fn lines(p: *Page, id: []const u8, want: []const []const u8) !void {
        const b = p.find(id);
        const got = p.tree.linesOf(b);
        var ok = got.len == want.len;
        for (got, 0..) |*l, i| {
            var s: std.ArrayList(u8) = .empty;
            defer s.deinit(testing.allocator);
            for (p.tree.fragsOf(l)) |f| try s.appendSlice(testing.allocator, f.text);
            if (i >= want.len or !std.mem.eql(u8, want[i], s.items)) {
                ok = false;
                std.debug.print("#{s} line {d}: '{s}'\n", .{ id, i, s.items });
            }
        }
        if (!ok) return error.WrongLines;
    }
};

fn check(html: []const u8, style: []const u8, width: f32, wants: anytype) !void {
    const p = try Page.init(html, style, width);
    defer p.deinit();
    inline for (wants) |w| try p.expect(w[0], w[1]);
}

test "block widths, automatic margins, borders and padding" {
    try check("<div id=a><div id=b>x</div></div><div id=c>y</div>",
        \\#a { padding: 10px; border: 2px solid; width: 200px } #b { margin: 0 auto; width: 50% }
        \\#c { box-sizing: border-box; width: 300px; max-width: 100px; padding: 5px; margin-left: 7px }
    , 400, .{
        .{ "a", .{ 0, 0, 224, 44 } }, .{ "b", .{ 62, 12, 100, 20 } }, .{ "c", .{ 7, 44, 100, 30 } },
    });
}

test "margins collapse between siblings, through parents and through empty blocks" {
    try check("<div id=a>x</div><div id=b>y</div><div id=c><p id=d>z</p></div><div id=e></div><div id=f>w</div>",
        \\#a { margin-bottom: 30px } #b { margin: 20px 0 -5px } #c { margin-top: 10px } #d { margin: 25px 0 15px }
        \\#e { margin: 40px 0 } #f { margin-top: 8px }
    , 100, .{
        // b: max(30, 20) below a. c and d: 25 - 5 below b. f: max(15, 40, 40, 8) below d.
        .{ "a", .{ 0, 0, 100, 20 } }, .{ "b", .{ 0, 50, 100, 20 } }, .{ "c", .{ 0, 90, 100, 20 } }, .{ "d", .{ 0, 90, 100, 20 } }, .{ "f", .{ 0, 150, 100, 20 } },
    });
}

test "padding or a new formatting context stops the collapse" {
    try check("<div id=a><p id=b>x</p></div><div id=c><p id=d>y</p></div>",
        \\p { margin: 10px 0 } #a { padding-top: 1px } #c { overflow: hidden }
    , 100, .{
        .{ "a", .{ 0, 0, 100, 31 } }, .{ "b", .{ 0, 11, 100, 20 } }, .{ "c", .{ 0, 41, 100, 40 } }, .{ "d", .{ 0, 51, 100, 20 } },
    });
}

test "text wraps at spaces; hyphens, <br>, nowrap, pre and long words" {
    // 60 px holds 10 characters.
    const p = try Page.init(
        \\<p id=a>aaa bbb  ccc
        \\ ddd</p><p id=b>aaaa <b>bbbb</b>cc dd</p><p id=c>self-made-man</p><p id=d>a<br>b<br></p>
        \\<p id=e>aa bb cc dd ee</p><pre id=f>a  b
        \\
        \\c</pre><p id=g>abcdefghijklmno pq</p><p id=h>abcdefghijklmno pq</p><p id=i>x --option</p>
    , "#e { white-space: nowrap } #h { overflow-wrap: break-word } #i { width: 48px }", 60);
    defer p.deinit();
    try p.lines("a", &.{ "aaa bbb", "ccc ddd" });
    try p.lines("b", &.{ "aaaa", "bbbbcc dd" });
    try p.lines("c", &.{ "self-made-", "man" });
    try p.lines("d", &.{ "a", "b" });
    try p.lines("e", &.{"aa bb cc dd ee"});
    try p.lines("f", &.{ "a  b", "", "c" });
    try p.lines("g", &.{ "abcdefghijklmno", "pq" });
    try p.lines("h", &.{ "abcdefghij", "klmno pq" });
    try p.lines("i", &.{ "x", "--option" });
}

test "floats: text beside them, clear, and boxes that keep clear of them" {
    try check(
        \\<div id=a></div><div id=b></div><p id=c>one two three four</p><div id=d>x</div><div id=e></div><div id=g>y</div>
    ,
        \\#a { float: left; width: 30px; height: 30px } #b { float: right; width: 40px; height: 50px; margin-left: 10px }
        \\p { margin: 0 } #d { overflow: hidden } #e { clear: left; height: 5px } #g { clear: both }
    , 200, .{
        .{ "a", .{ 0, 0, 30, 30 } },  .{ "b", .{ 160, 0, 40, 50 } }, .{ "c", .{ 0, 0, 200, 20 } },
        .{ "d", .{ 30, 20, 120, 20 } }, .{ "e", .{ 0, 40, 200, 5 } },  .{ "g", .{ 0, 50, 200, 20 } },
    });
    const p = try Page.init("<div id=a></div><p id=b>aaaa bbbb cccc dddd eeee</p>", "#a { float: left; width: 30px; height: 25px } p { margin: 0 }", 90);
    defer p.deinit();
    // Two lines of 60 px beside the float, then the full 90.
    try p.lines("b", &.{ "aaaa bbbb", "cccc dddd", "eeee" });
    try testing.expectEqual(@as(f32, 30), p.tree.linesOf(p.find("b"))[1].x);
    try testing.expectEqual(@as(f32, 0), p.tree.linesOf(p.find("b"))[2].x);
}

test "floats that do not fit drop below; shrink to fit" {
    try check("<div id=a>abc def</div><div id=b>x</div><div id=c>y</div>", "div { float: left } #b { width: 60px } #c { float: right; clear: left }", 100, .{
        .{ "a", .{ 0, 0, 42, 20 } }, .{ "b", .{ 0, 20, 60, 20 } }, .{ "c", .{ 94, 40, 6, 20 } },
    });
}

test "inline blocks sit on the baseline and wrap as units" {
    try check("<div id=w>a <span id=a>bb</span> <span id=b>c<br>d</span></div>", "span { display: inline-block; padding: 0 4px }", 60, .{
        // 'a ' is 12 px; 'bb' and its padding 20; a space 6; then 14.
        .{ "a", .{ 12, 20, 20, 20 } }, .{ "b", .{ 38, 0, 14, 40 } }, .{ "w", .{ 0, 0, 60, 40 } },
    });
}

test "alignment" {
    const p = try Page.init("<p id=a>ab</p><p id=b>ab</p><p id=c>aa bb cc dd</p>", "p { margin: 0 } #a { text-align: right } #b { text-align: center; text-indent: 10px } #c { text-align: justify; width: 54px }", 100);
    defer p.deinit();
    try testing.expectApproxEqAbs(@as(f32, 88), p.tree.linesOf(p.find("a"))[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 49), p.tree.linesOf(p.find("b"))[0].x, 0.01);
    // 'aa bb cc' is 48 px in 54: 3 px more for each of its two spaces.
    try testing.expectApproxEqAbs(@as(f32, 54), p.tree.linesOf(p.find("c"))[0].w, 0.01);
}

test "positioning" {
    try check(
        \\<div id=r><div id=a>x</div><p id=s>text</p><div id=b></div><div id=c>y</div><div id=d></div></div>
    ,
        \\#r { position: relative; margin: 10px; width: 200px; height: 100px; border: 5px solid }
        \\#a { position: absolute; right: 10px; top: 20px } #s { margin: 0 }
        \\#b { position: absolute; left: 10px; right: 30px; top: 5px; bottom: 15px }
        \\#c { position: absolute } #d { position: absolute; inset: 0; margin: auto; width: 20px; height: 10px }
    , 400, .{
        .{ "a", .{ 199, 35, 6, 20 } }, .{ "b", .{ 25, 20, 160, 80 } }, .{ "c", .{ 15, 35, 6, 20 } }, .{ "d", .{ 105, 60, 20, 10 } },
    });
}

test "tables: content widths, spans, fixed and percentage columns" {
    try check(
        \\<table id=t><tr><td id=a>aaaa<td id=b>b<tr><td id=c colspan=2>cccccccccc</table>
    , "table { border-spacing: 2px } td { padding: 0 }", 400, .{
        // 4 + 1 characters ask for 24 and 6; the spanning cell needs 60 - 2, shared 4 to 1.
        .{ "t", .{ 0, 0, 64, 46 } }, .{ "a", .{ 2, 2, 46.4, 20 } }, .{ "b", .{ 50.4, 2, 11.6, 20 } }, .{ "c", .{ 2, 24, 60, 20 } },
    });
    try check(
        \\<table id=t width=200><tr><td id=a width=50>a<td id=b>b<td id=c width="25%">c</table>
    , "table { border-spacing: 0 } td { padding: 0 }", 400, .{
        .{ "a", .{ 0, 0, 50, 20 } }, .{ "b", .{ 50, 0, 100, 20 } }, .{ "c", .{ 150, 0, 50, 20 } },
    });
    try check(
        \\<table id=t><caption id=k>cap</caption><tr><td id=a rowspan=2>a<br>a<br>a<td id=b>b<tr><td id=c>c</table>
    , "table { border-spacing: 0 } td { padding: 0; vertical-align: top }", 400, .{
        .{ "k", .{ 0, 0, 18, 20 } }, .{ "a", .{ 0, 20, 9, 60 } }, .{ "b", .{ 9, 20, 9, 20 } }, .{ "c", .{ 9, 40, 9, 40 } },
    });
}

test "table cells centre their content and wrap when the table is narrow" {
    try check("<table id=t><tr><td id=a><p id=p>x</p><td id=b>aa bb</table>", "table { border-spacing: 0 } td { padding: 0 } p { margin: 0 }", 20, .{
        // Only the second column can use more than its 12 px minimum, so it gets the spare 2.
        .{ "a", .{ 0, 0, 6, 40 } }, .{ "p", .{ 0, 10, 6, 20 } }, .{ "b", .{ 6, 0, 14, 40 } },
    });
}

test "flex: growing, shrinking, wrapping, alignment" {
    try check("<div id=f><div id=a>a</div><div id=b>b<br>b</div><div id=c>c</div></div>",
        \\#f { display: flex; gap: 10px; width: 200px } #a { flex: 1 } #b { flex: 2; align-self: center } #c { width: 30px; align-self: flex-end }
    , 400, .{
        .{ "a", .{ 0, 0, 50, 40 } }, .{ "b", .{ 60, 0, 100, 40 } }, .{ "c", .{ 170, 20, 30, 20 } },
    });
    try check("<div id=f><div id=a></div><div id=b></div><div id=c></div></div>",
        \\#f { display: flex; flex-wrap: wrap; width: 100px; justify-content: space-between } #f div { width: 40px; height: 10px }
    , 400, .{
        .{ "a", .{ 0, 0, 40, 10 } }, .{ "b", .{ 60, 0, 40, 10 } }, .{ "c", .{ 0, 10, 40, 10 } }, .{ "f", .{ 0, 0, 100, 20 } },
    });
    try check("<div id=f><div id=a></div><div id=b></div></div>",
        \\#f { display: flex; width: 100px } #a { width: 100px; height: 10px } #b { width: 100px; flex-shrink: 3; height: 10px }
    , 400, .{ .{ "a", .{ 0, 0, 75, 10 } }, .{ "b", .{ 75, 0, 25, 10 } } });
}

test "flex columns, and a stretched row centring what is in it" {
    try check("<div id=f><div id=a>a</div><div id=b>b</div></div>", "#f { display: flex; flex-direction: column; height: 100px; align-items: center } #b { flex: 1 }", 60, .{
        .{ "a", .{ 27, 0, 6, 20 } }, .{ "b", .{ 27, 20, 6, 80 } },
    });
    try check("<div id=f><div id=a><span id=s>a</span></div><div id=b></div></div>", "#f, #a { display: flex } #a { align-items: center } #b { height: 60px }", 60, .{
        .{ "a", .{ 0, 0, 6, 60 } }, .{ "s", .{ 0, 20, 6, 20 } },
    });
}

test "a flex container's min-height counts when its items are centred" {
    try check("<div id=f><div id=a>a</div><div id=b>b</div></div>", "#f { display: flex; align-items: center; min-height: 60px } #b { align-self: stretch }", 60, .{
        .{ "f", .{ 0, 0, 60, 60 } }, .{ "a", .{ 0, 20, 6, 20 } }, .{ "b", .{ 6, 0, 6, 60 } },
    });
}

test "grid: tracks, areas, spans, automatic placement" {
    try check("<div id=g><div id=a>a</div><div id=b>b</div><div id=c>c</div><div id=d>d</div></div>",
        \\#g { display: grid; grid-template-columns: 50px 1fr 2fr; column-gap: 10px; row-gap: 5px } #c { grid-column: span 2 }
    , 220, .{
        // 150 px left for three shares.
        .{ "a", .{ 0, 0, 50, 20 } }, .{ "b", .{ 60, 0, 50, 20 } }, .{ "c", .{ 0, 25, 110, 20 } }, .{ "d", .{ 120, 25, 100, 20 } },
    });
    try check("<div id=g><main id=m>m</main><nav id=n>n<br>n</nav><header id=h>h</header></div>",
        \\#g { display: grid; grid-template: 'h h' 30px 'n m' auto / 40px minmax(0, 1fr) }
        \\#h { grid-area: h } #n { grid-area: n } #m { grid-area: m }
    , 200, .{
        .{ "h", .{ 0, 0, 200, 30 } }, .{ "n", .{ 0, 30, 40, 40 } }, .{ "m", .{ 40, 30, 160, 40 } },
    });
    try check("<div id=g><i id=a></i><i id=b></i><i id=c></i></div>", "#g { display: grid; grid-template-columns: repeat(auto-fill, minmax(60px, 1fr)) } i { height: 10px }", 130, .{
        .{ "a", .{ 0, 0, 65, 10 } }, .{ "b", .{ 65, 0, 65, 10 } }, .{ "c", .{ 0, 10, 65, 10 } },
    });
}

test "images keep their shape and their room" {
    try check("<img id=a width=100 height=50><img id=b width=400 height=200>", "img { display: block; max-width: 100%; height: auto }", 200, .{
        .{ "a", .{ 0, 0, 100, 50 } }, .{ "b", .{ 0, 50, 200, 100 } },
    });
}

test "a stretched item gives percentage heights something to be of" {
    // 120 px of grid row: the column inside fills it and spreads its three 16 px lines, with
    // (120 - 48) / 2 between them. The picture takes half of its 100 px cell.
    try check("<div class=g><div><div class=c><p id=a></p><p id=b></p><p id=c></p></div></div></div><div class=f><div><img id=d width=10 height=5></div></div>", ".g { display: grid; height: 120px } .c { display: flex; flex-direction: column; justify-content: space-between; height: 100% } p { margin: 0; height: 16px } .f { display: flex; height: 100px } img { display: block; width: 30px; height: 50% }", 200, .{
        .{ "a", .{ 0, 0, 200, 16 } }, .{ "b", .{ 0, 52, 200, 16 } }, .{ "c", .{ 0, 104, 200, 16 } }, .{ "d", .{ 0, 120, 30, 50 } },
    });
}

test "absolute boxes without offsets go where their container aligns them" {
    const rules = "div { width: 100px; height: 50px } i { position: absolute; width: 20px; height: 10px }";
    try check("<div style='display:grid;align-items:center'><i id=a></i></div><div style='display:grid;place-items:end'><i id=b></i></div><div style='display:flex;align-items:center;justify-content:center'><i id=c></i></div><div style='display:flex;justify-content:flex-end'><i id=d style='align-self:flex-end;margin-right:5px'></i></div>", rules, 200, .{
        .{ "a", .{ 0, 20, 20, 10 } }, .{ "b", .{ 80, 90, 20, 10 } }, .{ "c", .{ 40, 120, 20, 10 } }, .{ "d", .{ 75, 190, 20, 10 } },
    });
}

test "a positioned inline box holds the absolute boxes inside it" {
    // Two inline blocks of 30 px stand before the span, which is as wide as the one inside it.
    try check("<p><b></b><b></b><span><b></b><i id=a></i></span><b></b></p>", "p { margin: 0; font-size: 0; line-height: 0 } b { display: inline-block; width: 30px; height: 10px } span { position: relative } i { position: absolute; left: 0; right: 0; top: 0; height: 4px }", 200, .{
        .{ "a", .{ 60, 10, 30, 4 } },
    });
}

test "a closed details shows its first summary only, whatever the page says" {
    try check("<details><summary id=a></summary><section id=x></section></details><details open><summary id=b></summary><section id=c></section></details>", "summary, section { display: flex; height: 10px }", 200, .{
        .{ "a", .{ 0, 0, 200, 10 } }, .{ "b", .{ 0, 10, 200, 10 } }, .{ "c", .{ 0, 20, 200, 10 } },
    });
}

test "min-width: fit-content keeps a flex item as wide as its content" {
    // Two items that hold 60 px each, in 100 px: they cannot both fit, so the second wraps.
    try check("<div class=f><a id=a><i></i></a><a id=b><i></i></a></div>", ".f { display: flex; flex-wrap: wrap } a { flex: 1 1 0; min-width: fit-content; overflow: hidden } i { display: block; width: 60px; height: 10px }", 100, .{
        .{ "a", .{ 0, 0, 100, 10 } }, .{ "b", .{ 0, 10, 100, 10 } },
    });
}

test "min-width lets a grid column shrink below its content" {
    // Each item holds a 300 px box. The first column may shrink to nothing, the second to 40 px
    // and its 10 px of padding, and the third may not shrink.
    try check("<div class=g><div id=a style='min-width: 0'><i></i></div></div><div class=g><div id=b style='min-width: 40px; padding-left: 10px'><i></i></div></div><div class=g><div id=c><i></i></div></div>", ".g { display: grid; grid-template-columns: auto; width: 30px } i { display: block; width: 300px; height: 10px }", 400, .{
        .{ "a", .{ 0, 0, 30, 10 } }, .{ "b", .{ 0, 10, 50, 10 } }, .{ "c", .{ 0, 20, 300, 10 } },
    });
}

test "deep and wide pages finish" {
    // On a thread with the stack the browser gives layout.
    const T = struct {
        fn run(failed: *bool) void {
            inline for (.{ "<div>", "<span>", "<table><tr><td>", "<div style='display:flex'>", "<div style='float:left'>", "<div style='display:inline-block'>", "<div style='display:grid'>", "<ul><li>" }) |piece| {
                var html: std.ArrayList(u8) = .empty;
                defer html.deinit(testing.allocator);
                for (0..3000) |_| html.appendSlice(testing.allocator, piece ++ "x ") catch return;
                const p = Page.init(html.items, "", 300) catch {
                    failed.* = true;
                    return;
                };
                p.deinit();
            }
        }
    };
    var failed = false;
    const t = try std.Thread.spawn(.{ .stack_size = 256 << 20 }, T.run, .{&failed});
    t.join();
    try testing.expect(!failed);
}
