//! The headless commands: `shot`, `check`, `tree` and `diff`. help.txt is their manual.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zwin = @import("zwin");
const core = @import("zbrowse_core");
const describe = @import("describe.zig");
const check = @import("check.zig");
const session_mod = @import("session.zig");
const scripts = @import("../script/command.zig");
const compare = @import("compare.zig");
const Session = session_mod.Session;
const View = describe.View;
const Page = core.page.Page;
const Color = core.values.Color;
const Rect = core.list.Rect;
const dom = core.dom;

pub const help = @embedFile("help.txt");

pub const Exit = enum(u8) { ok = 0, found = 1, usage = 2, not_loaded = 3, cannot_judge = 4 };

/// `boxes` is for tools/similarity.py: every element's box, named by its place in the tree.
pub const Command = enum { shot, check, tree, diff, boxes };

pub const Args = struct {
    targets: [2]?[]const u8 = .{ null, null },
    out: ?[]const u8 = null,
    widths: []const u32 = &.{},
    height: ?u32 = null,
    path: ?[]const u8 = null,
    dark: bool = false,
    json: bool = false,
    full: bool = false,
    element: ?[]const u8 = null,
    scale: f32 = 1,
    strict: bool = false,
    scripts: bool = false,
    do: std.ArrayList([]const u8) = .empty,
    external: bool = false,
    links: bool = true,
    max: usize = 300,
    tolerance: u8 = 8,
    max_changed: f32 = 0,
};

const Run = struct {
    gpa: Allocator,
    io: std.Io,
    a: Allocator,
    fonts: *core.text.Fonts,
    args: Args,
    out: *std.Io.Writer,

    fn heightFor(r: *const Run, w: u32) u32 {
        return r.args.height orelse if (w <= 480) 844 else if (w <= 1024) 1024 else 800;
    }

    fn options(r: *const Run, w: u32) core.page.Options {
        return .{ .width = @floatFromInt(w), .height = @floatFromInt(r.heightFor(w)), .density = r.args.scale, .dark = r.args.dark };
    }

    fn usage(r: *Run, comptime fmt: []const u8, args: anytype) !Exit {
        try r.out.print("zbrowse: " ++ fmt ++ "\nTry: zbrowse --help\n", args);
        return .usage;
    }

    fn address(r: *Run, s: *Session) ![]const u8 {
        const p = r.args.path orelse return s.address;
        const u = core.url.parse(r.a, p, &s.origin) catch return s.address;
        return if (u.sameOrigin(&s.origin)) try u.toString(r.a) else s.address;
    }

    const Side = struct { s: *Session, p: *Page, status: u16 };

    /// Load a target, or say why not.
    fn load(r: *Run, target: []const u8, exit: *Exit) !?Side {
        const s = Session.open(r.gpa, r.io, r.fonts, target) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                exit.* = .not_loaded;
                try r.failed(target, "there is no such file or folder, and it does not read as an address");
                return null;
            },
        };
        errdefer s.deinit();
        if (r.args.scripts) {
            s.scripts = r.options(r.args.widths[0]);
            s.steps = r.args.do.items;
        }
        const where = try r.address(s);
        const l = s.load(where) catch |e| {
            defer s.deinit();
            if (e == error.OutOfMemory) return error.OutOfMemory;
            exit.* = .not_loaded;
            const o = s.outcomes.items[s.outcomes.items.len - 1];
            const why = if (e == error.NotAPage) "it is not an HTML page" else if (o.failure) |f| f.text() else try o.why(r.a);
            try r.failed(where, why);
            return null;
        };
        return .{ .s = s, .p = l.page, .status = l.status };
    }

    fn failed(r: *Run, where: []const u8, why: []const u8) !void {
        if (r.args.json) {
            var j: std.json.Stringify = .{ .writer = r.out, .options = .{ .whitespace = .indent_1 } };
            try j.beginObject();
            try head(&j, .not_loaded);
            try j.objectField("reason");
            try j.write(why);
            try j.objectField("page_url");
            try j.write(try describe.clean(r.a, where, 400));
            try j.endObject();
            try r.out.writeByte('\n');
        } else try r.out.print("NOT LOADED {s}: {s}\n", .{ try describe.quoted(r.a, where, 300), why });
    }

    fn head(j: *std.json.Stringify, e: Exit) !void {
        try j.objectField("tool");
        try j.write("zbrowse");
        try j.objectField("notice");
        try j.write(describe.json_notice);
        try j.objectField("result");
        try j.write(@tagName(e));
        try j.objectField("exit");
        try j.write(@intFromEnum(e));
    }

    fn pageHead(r: *Run, j: *std.json.Stringify, p: *const Page, status: u16) !void {
        try j.objectField("page_url");
        const u = try p.url.toString(r.a);
        try j.write(try describe.clean(r.a, u, 400));
        try j.objectField("page_title");
        try j.write(try describe.clean(r.a, p.title, 200));
        try j.objectField("http_status");
        try j.write(status);
    }

    fn box(j: *std.json.Stringify, r: Rect) !void {
        try j.beginArray();
        for ([4]f32{ r.x, r.y, r.w, r.h }) |v| try j.write(@as(i64, @intFromFloat(@round(std.math.clamp(v, -1e7, 1e7)))));
        try j.endArray();
    }

    // ---- shot ---------------------------------------------------------------------------------

    /// Draw a part of the page. `verdict` that is not ok is stamped across the top.
    fn draw(r: *Run, p: *Page, area: Rect, v: describe.Verdict) !zr.Surface {
        const k = r.args.scale;
        const w: u32 = @intFromFloat(std.math.clamp(@round(area.w * k), 1, 16000));
        const h: u32 = @intFromFloat(std.math.clamp(@round(area.h * k), 1, 16000));
        var s = try zr.Surface.init(r.gpa, w, h);
        errdefer s.deinit(r.gpa);
        var painter: core.render.Renderer = .{ .gpa = r.gpa, .fonts = r.fonts, .pictures = p.pictures() };
        defer painter.deinit();
        painter.draw(s, &p.display, .{ .scale = k, .x = area.x, .y = area.y, .area = s.bounds(), .invert = p.invert, .paper = Color.hex(if (p.options.dark) 0x1c1b22 else 0xffffff) }, &p.offsets, &.{});
        if (!v.ok) r.stamp(s, v.reason);
        return s;
    }

    /// A blank picture must not look like a pass.
    fn stamp(r: *Run, s: zr.Surface, reason: []const u8) void {
        const c = zr.Canvas.init(s);
        c.fill(zr.Rect.init(0, 0, @intCast(s.width), 64), zr.color.rgb(0xb3261e));
        const lines = [2][]const u8{ "zbrowse: CANNOT JUDGE THIS PAGE", reason };
        for (lines, 0..) |t, i| {
            var it = core.text.Iterator.init(r.fonts, core.text.fontId(.sans, i == 0, false), if (i == 0) 18 else 13, t, 0);
            while (it.next()) |g| {
                const e = r.fonts.bitmap(g.g, it.px, 0) catch continue;
                if (e.w == 0) continue;
                const stride = r.fonts.pageStride();
                c.mask(12 + @as(i32, @intFromFloat(g.x)) + e.left, (if (i == 0) @as(i32, 27) else 50) + e.top, .{ .data = r.fonts.page(e.page)[@as(usize, e.y) * stride + e.x ..], .width = e.w, .height = e.h, .stride = stride }, zr.color.rgb(0xffffff));
            }
        }
    }

    fn write(r: *Run, path: []const u8, s: zr.Surface) !void {
        try zwin.png.write(r.gpa, path, s);
    }

    /// `out.png` for one width, `out-390.png` for each of several.
    fn nameFor(r: *Run, w: u32) ![]const u8 {
        const base = r.args.out orelse "zbrowse.png";
        if (r.args.widths.len < 2) return base;
        const stem = if (std.ascii.endsWithIgnoreCase(base, ".png")) base[0 .. base.len - 4] else base;
        return std.fmt.allocPrint(r.a, "{s}-{d}.png", .{ stem, w });
    }

    fn shot(r: *Run) !Exit {
        var exit: Exit = .ok;
        const l = try r.load(r.args.targets[0].?, &exit) orelse return exit;
        defer l.s.deinit();
        defer l.s.close(l.p);
        const Shot = struct { file: []const u8, w: u32, h: u32, page_h: u32, width: u32 };
        var shots: std.ArrayList(Shot) = .empty;
        var verdict: describe.Verdict = .{};
        var gap_count: usize = 0;
        for (r.args.widths) |w| {
            try l.s.layout(l.p, r.options(w));
            const v = describe.judge(l.p);
            if (!v.ok or verdict.ok) verdict = v;
            const view = try View.init(r.a, l.p);
            var area: Rect = .{ .w = @floatFromInt(w), .h = if (r.args.full) @max(l.p.display.height, 1) else @floatFromInt(r.heightFor(w)) };
            if (r.args.element) |sel| {
                const found = try view.find(sel) orelse return r.usage("not a valid selector: {s}", .{sel});
                if (found.len == 0) {
                    try r.out.print("no element matches the selector you gave, at width {d}\n", .{w});
                    return .found;
                }
                area = view.rects[found[0]];
                if (area.w < 1 or area.h < 1) {
                    try r.out.print("the element is on the page but takes no room, at width {d}\n", .{w});
                    return .found;
                }
            }
            var s = try r.draw(l.p, area, v);
            defer s.deinit(r.gpa);
            const name = try r.nameFor(w);
            try r.write(name, s);
            try shots.append(r.a, .{ .file = name, .w = s.width, .h = s.height, .page_h = @intFromFloat(@min(1e9, l.p.display.height)), .width = w });
            gap_count = (try check.gaps(r.a, &view, l.s)).len;
        }
        if (!verdict.ok) exit = .cannot_judge;
        const lost = for (l.s.outcomes.items) |o| {
            if (o.kind != .document and !o.ok()) break true;
        } else false;
        if (r.args.json) {
            var j: std.json.Stringify = .{ .writer = r.out, .options = .{ .whitespace = .indent_1 } };
            try j.beginObject();
            try head(&j, exit);
            if (!verdict.ok) {
                try j.objectField("reason");
                try j.write(verdict.reason);
            }
            try r.pageHead(&j, l.p, l.status);
            try j.objectField("shots");
            try j.beginArray();
            for (shots.items) |s| {
                try j.beginObject();
                inline for (.{ "file", "width", "w", "h", "page_h" }, .{ "file", "window_width", "png_width", "png_height", "full_height" }) |f, n| {
                    try j.objectField(n);
                    try j.write(@field(s, f));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.objectField("gaps");
            try j.write(gap_count);
            if (r.args.scripts) try scripts.reportJson(&j, r.a, l.s.live);
            try j.endObject();
            try r.out.writeByte('\n');
        } else {
            for (shots.items) |s| try r.out.print("{s}: {d}x{d} px, window {d} wide, page {d} high\n", .{ s.file, s.w, s.h, s.width, s.page_h });
            if (!verdict.ok) try r.out.print("CANNOT JUDGE: {s}. The picture is not what a visitor sees.\n", .{verdict.reason});
            if (l.status >= 400) try r.out.print("The server answered HTTP {d}.\n", .{l.status});
            if (lost) try r.out.writeAll("Some style sheets or pictures did not load; zbrowse check lists them.\n");
            if (r.args.scripts) try scripts.report(r.out, r.a, l.s.live);
            if (gap_count > 0) try r.out.print("{d} things on the page are beyond zbrowse, so the picture differs from a browser's; zbrowse check lists them as gaps.\n", .{gap_count});
        }
        return exit;
    }

    // ---- check --------------------------------------------------------------------------------

    fn doCheck(r: *Run) !Exit {
        var exit: Exit = .ok;
        const l = try r.load(r.args.targets[0].?, &exit) orelse return exit;
        defer l.s.deinit();
        defer l.s.close(l.p);
        var list: std.ArrayList(check.Finding) = .empty;
        var verdict: describe.Verdict = .{};
        var gaps: []const check.Gap = &.{};
        var unjudged: usize = 0;
        for (r.args.widths, 0..) |w, i| {
            try l.s.layout(l.p, r.options(w));
            const v = describe.judge(l.p);
            if (!v.ok or verdict.ok) verdict = v;
            const view = try View.init(r.a, l.p);
            var c: check.Checker = .{ .a = r.a, .v = &view, .width = @floatFromInt(w), .bit = @as(u32, 1) << @intCast(i), .out = &list };
            try c.layout();
            unjudged = @max(unjudged, c.unjudged);
            if (i + 1 == r.args.widths.len) {
                c.bit = (@as(u32, 1) << @intCast(r.args.widths.len)) - 1;
                try c.document();
                try c.resources(l.s, r.args.external, r.args.links);
                gaps = try check.gaps(r.a, &view, l.s);
            }
        }
        if (l.status >= 400) try list.insert(r.a, 0, .{ .rule = "http", .level = .@"error", .message = try std.fmt.allocPrint(r.a, "the server answered HTTP {d}", .{l.status}), .widths = std.math.maxInt(u32) });
        var errors: usize = 0;
        var warnings: usize = 0;
        for (list.items) |f| switch (f.level) {
            .@"error" => errors += 1,
            .warning => warnings += 1,
            .note => {},
        };
        exit = if (!verdict.ok) .cannot_judge else if (errors > 0 or (r.args.strict and warnings > 0)) .found else .ok;
        std.mem.sort(check.Finding, list.items, {}, struct {
            fn less(_: void, x: check.Finding, y: check.Finding) bool {
                return @intFromEnum(x.level) < @intFromEnum(y.level);
            }
        }.less);

        if (r.args.json) {
            var j: std.json.Stringify = .{ .writer = r.out, .options = .{ .whitespace = .indent_1 } };
            try j.beginObject();
            try head(&j, exit);
            if (!verdict.ok) {
                try j.objectField("reason");
                try j.write(verdict.reason);
            }
            try r.pageHead(&j, l.p, l.status);
            inline for (.{ "errors", "warnings", "contrast_not_judged", "empty_script_elements" }, .{ errors, warnings, unjudged, verdict.islands }) |n, v| {
                try j.objectField(n);
                try j.write(v);
            }
            try j.objectField("findings");
            try j.beginArray();
            for (list.items) |f| {
                try j.beginObject();
                try j.objectField("rule");
                try j.write(f.rule);
                try j.objectField("level");
                try j.write(@tagName(f.level));
                try j.objectField("message");
                try j.write(f.message);
                try j.objectField("count");
                try j.write(f.count);
                try j.objectField("widths");
                try j.beginArray();
                for (r.args.widths, 0..) |w, i| if (f.widths >> @intCast(i) & 1 == 1) try j.write(w);
                try j.endArray();
                if (f.line > 0) {
                    try j.objectField("line");
                    try j.write(f.line);
                }
                if (f.box.w > 0) {
                    try j.objectField("box");
                    try box(&j, f.box);
                }
                if (f.selector.len > 0) {
                    try j.objectField("page_selector");
                    try j.write(try describe.clean(r.a, f.selector, 300));
                }
                if (f.page_text.len > 0) {
                    try j.objectField("page_text");
                    try j.write(try describe.clean(r.a, f.page_text, 200));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.objectField("gaps");
            try j.beginArray();
            for (gaps) |g| {
                try j.beginObject();
                try j.objectField("what");
                try j.write(g.what);
                try j.objectField("effect");
                try j.write(g.effect);
                try j.objectField("count");
                try j.write(g.count);
                if (g.selector.len > 0) {
                    try j.objectField("page_selector");
                    try j.write(try describe.clean(r.a, g.selector, 300));
                }
                if (g.page_text.len > 0) {
                    try j.objectField("page_text");
                    try j.write(try describe.clean(r.a, g.page_text, 200));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.endObject();
            try r.out.writeByte('\n');
            return exit;
        }
        if (!verdict.ok) try r.out.print("CANNOT JUDGE: {s}. What follows is not a verdict on the page.\n", .{verdict.reason});
        try r.out.print("{s}: {d} errors, {d} warnings, {d} gaps, at widths", .{ if (exit == .ok) "OK" else if (exit == .found) "FAULTS" else "UNKNOWN", errors, warnings, gaps.len });
        for (r.args.widths) |w| try r.out.print(" {d}", .{w});
        try r.out.writeByte('\n');
        if (list.items.len + gaps.len > 0) try r.out.print("{s}\n", .{describe.notice});
        for (list.items) |f| {
            try r.out.print("{s} {s}", .{ switch (f.level) {
                .@"error" => "error  ",
                .warning => "warning",
                .note => "note   ",
            }, f.rule });
            if (f.count > 1) try r.out.print(" x{d}", .{f.count});
            if (f.line > 0) try r.out.print(" line {d}", .{f.line});
            if (@popCount(f.widths) < r.args.widths.len) {
                try r.out.writeAll(" at");
                for (r.args.widths, 0..) |w, i| if (f.widths >> @intCast(i) & 1 == 1) try r.out.print(" {d}", .{w});
            }
            if (f.selector.len > 0 and !std.mem.startsWith(u8, f.selector, "line ")) try r.out.print("{s} {s}", .{ if (f.count > 1) ", e.g." else "", try describe.quoted(r.a, f.selector, 200) });
            if (f.box.w > 0) try r.out.print(" [{d:.0},{d:.0} {d:.0}x{d:.0}]", .{ f.box.x, f.box.y, f.box.w, f.box.h });
            try r.out.print(": {s}", .{f.message});
            if (f.page_text.len > 0) try r.out.print(" {s}", .{try describe.quoted(r.a, f.page_text, 80)});
            try r.out.writeByte('\n');
        }
        for (gaps) |g| {
            try r.out.print("gap     {s} x{d}: {s}", .{ g.what, g.count, g.effect });
            if (g.selector.len > 0) try r.out.print(", e.g. {s}", .{try describe.quoted(r.a, g.selector, 120)});
            if (g.page_text.len > 0) try r.out.print(" {s}", .{try describe.quoted(r.a, g.page_text, 80)});
            try r.out.writeByte('\n');
        }
        if (verdict.islands > 0) try r.out.print("note    {d} empty custom elements wait for JavaScript and are blank here\n", .{verdict.islands});
        if (unjudged > 0) try r.out.print("note    contrast of {d} pieces of text over pictures or gradients was not judged\n", .{unjudged});
        return exit;
    }

    // ---- tree ----------------------------------------------------------------------------------

    fn role(d: *const dom.Document, n: dom.NodeId) ?[]const u8 {
        if (d.attr(n, "role")) |x| if (x.len > 0 and x.len < 20) {
            for (x) |c| if (!std.ascii.isLower(c)) return "generic";
            return x;
        };
        return switch (d.get(n).tag) {
            .h1 => "heading1",
            .h2 => "heading2",
            .h3 => "heading3",
            .h4, .h5, .h6 => "heading4+",
            .a => if (d.attr(n, "href") != null) "link" else null,
            .button => "button",
            .input, .textarea => "field",
            .select => "select",
            .img => "image",
            .nav => "navigation",
            .main => "main",
            .header => "header",
            .footer => "footer",
            .aside => "aside",
            .section => "section",
            .article => "article",
            .form => "form",
            .ul, .ol => "list",
            .li => "item",
            .table => "table",
            .tr => "row",
            .td, .th => "cell",
            .p => "paragraph",
            .pre => "code",
            .iframe => "frame",
            .label => "label",
            .blockquote => "quote",
            .figure => "figure",
            else => null,
        };
    }

    /// Text directly in an element or in the inline elements it holds.
    fn ownText(r: *Run, v: *const View, n: dom.NodeId) ![]const u8 {
        const d = &v.p.doc;
        var out: std.ArrayList(u8) = .empty;
        var c = d.nextInTree(n, n);
        while (c != dom.none) {
            const x = d.get(c);
            if (x.kind == .text) try out.appendSlice(r.a, x.data);
            const skip = x.kind == .element and (x.tag == .script or x.tag == .style or (if (v.p.styles.of[c]) |s| s.display != .@"inline" or role(d, c) != null and x.tag != .a else true));
            c = if (skip) d.nextSkippingChildren(c, n) else d.nextInTree(c, n);
        }
        return std.mem.trim(u8, out.items, " \t\n\r");
    }

    const Node = struct { id: dom.NodeId, depth: usize, role: []const u8, text: []const u8 };

    fn outline(r: *Run, v: *const View, n: dom.NodeId, depth: usize, level: usize, out: *std.ArrayList(Node)) !void {
        const d = &v.p.doc;
        const e = d.get(n);
        var next = depth;
        if (e.kind == .element) {
            const s = v.p.styles.of[n] orelse return;
            if (s.display == .none or e.ns != .html) return;
            const known = role(d, n);
            var text: []const u8 = "";
            if (e.tag == .img) text = d.attr(n, "alt") orelse "" else if (e.tag == .input) text = (if (std.ascii.eqlIgnoreCase(d.attr(n, "type") orelse "", "password")) null else d.liveValue(n)) orelse d.attr(n, "value") orelse d.attr(n, "placeholder") orelse "" else if (s.display != .@"inline" or known != null) text = try r.ownText(v, n);
            // Boxes that neither mean nor say anything are left out.
            if (known != null or text.len > 0) {
                try out.append(r.a, .{ .id = n, .depth = depth, .role = known orelse "block", .text = text });
                next += 1;
            }
        }
        if (level > 600) return;
        var c = e.first;
        while (c != dom.none) : (c = d.get(c).next) if (d.get(c).kind == .element) try r.outline(v, c, next, level + 1, out);
    }

    fn tree(r: *Run) !Exit {
        var exit: Exit = .ok;
        const l = try r.load(r.args.targets[0].?, &exit) orelse return exit;
        defer l.s.deinit();
        defer l.s.close(l.p);
        const w = r.args.widths[0];
        try l.s.layout(l.p, r.options(w));
        const verdict = describe.judge(l.p);
        if (!verdict.ok) exit = .cannot_judge;
        const v = try View.init(r.a, l.p);
        const d = &l.p.doc;
        var nodes: std.ArrayList(Node) = .empty;
        var picked: []const dom.NodeId = &.{};
        if (r.args.element) |sel| {
            picked = try v.find(sel) orelse return r.usage("not a valid selector: {s}", .{sel});
            if (picked.len == 0) {
                try r.out.print("no element matches the selector you gave, at width {d}\n", .{w});
                return .found;
            }
            for (picked) |n| try r.outline(&v, n, 0, 0, &nodes);
        } else try r.outline(&v, if (d.find(.body) != dom.none) d.find(.body) else dom.Document.root, 0, 0, &nodes);
        const shown = nodes.items[0..@min(nodes.items.len, r.args.max)];

        if (r.args.json) {
            var j: std.json.Stringify = .{ .writer = r.out, .options = .{ .whitespace = .minified } };
            try j.beginObject();
            try head(&j, exit);
            if (!verdict.ok) {
                try j.objectField("reason");
                try j.write(verdict.reason);
            }
            try r.pageHead(&j, l.p, l.status);
            try j.objectField("width");
            try j.write(w);
            try j.objectField("omitted");
            try j.write(nodes.items.len - shown.len);
            try j.objectField("nodes");
            try j.beginArray();
            for (shown) |n| {
                try j.beginObject();
                try j.objectField("depth");
                try j.write(n.depth);
                // A role attribute is the page's own word.
                try j.objectField("page_role");
                try j.write(n.role);
                try j.objectField("box");
                try box(&j, v.rects[n.id]);
                try j.objectField("line");
                try j.write(v.line(n.id));
                try j.objectField("page_selector");
                try j.write(try describe.clean(r.a, try v.selector(n.id), 300));
                if (n.text.len > 0) {
                    try j.objectField("page_text");
                    try j.write(try describe.clean(r.a, n.text, 200));
                }
                try j.endObject();
            }
            try j.endArray();
            if (picked.len > 0) {
                try j.objectField("styles");
                try j.beginArray();
                for (picked[0..@min(picked.len, 20)]) |n| {
                    try j.beginObject();
                    try j.objectField("page_selector");
                    try j.write(try describe.clean(r.a, try v.selector(n), 300));
                    if (v.p.styles.of[n]) |s| for (try r.computed(s, &v, n)) |kv| {
                        try j.objectField(kv[0]);
                        try j.write(kv[1]);
                    };
                    try j.endObject();
                }
                try j.endArray();
            }
            if (r.args.scripts) try scripts.reportJson(&j, r.a, l.s.live);
            try j.endObject();
            try r.out.writeByte('\n');
            return exit;
        }
        if (r.args.scripts) try scripts.report(r.out, r.a, l.s.live);
        if (!verdict.ok) try r.out.print("CANNOT JUDGE: {s}.\n", .{verdict.reason});
        try r.out.print("{s} width {d}, page {d:.0} high. Boxes are [x,y wxh]. {s}\n", .{ try describe.quoted(r.a, l.p.title, 100), w, l.p.display.height, describe.notice });
        for (shown) |n| {
            try r.out.splatByteAll(' ', @min(n.depth, 40) * 2);
            const b = v.rects[n.id];
            const own = d.attr(n.id, "role") != null;
            if (own) try r.out.print("{s}", .{try describe.quoted(r.a, n.role, 20)}) else try r.out.writeAll(n.role);
            try r.out.print(" [{d:.0},{d:.0} {d:.0}x{d:.0}]", .{ b.x, b.y, b.w, b.h });
            if (n.text.len > 0) try r.out.print(" {s}", .{try describe.quoted(r.a, n.text, 100)});
            try r.out.writeByte('\n');
        }
        if (shown.len < nodes.items.len) try r.out.print("{d} more; use --max or --element\n", .{nodes.items.len - shown.len});
        for (picked[0..@min(picked.len, 5)]) |n| if (v.p.styles.of[n]) |s| {
            try r.out.print("style of {s} line {d}:", .{ try describe.quoted(r.a, try v.selector(n), 200), v.line(n) });
            for (try r.computed(s, &v, n)) |kv| try r.out.print(" {s}: {s};", .{ kv[0], kv[1] });
            try r.out.writeByte('\n');
        };
        return exit;
    }

    fn hex(r: *Run, c: Color) ![]const u8 {
        return if (c.a == 255) std.fmt.allocPrint(r.a, "#{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b }) else std.fmt.allocPrint(r.a, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b, c.a });
    }

    fn sides(r: *Run, v: [4]f32) ![]const u8 {
        return std.fmt.allocPrint(r.a, "{d:.1}px {d:.1}px {d:.1}px {d:.1}px", .{ v[0], v[1], v[2], v[3] });
    }

    fn dashed(r: *Run, k: core.props.Kw) ![]const u8 {
        const s = try r.a.dupe(u8, @tagName(k));
        for (s) |*c| if (c.* == '_') {
            c.* = '-';
        };
        return s;
    }

    fn computed(r: *Run, s: *const core.style.Style, v: *const View, node: dom.NodeId) ![]const [2][]const u8 {
        var out: std.ArrayList([2][]const u8) = .empty;
        const t = &v.p.tree;
        const id = for (t.boxes.items, 0..) |*b, i| {
            if (b.node == node and !b.anonymous and b.kind != .text) break i;
        } else null;
        const font: core.text.FontId = s.face;
        const names = [_][]const u8{ "serif", "sans-serif", "monospace" };
        try out.append(r.a, .{ "display", try r.dashed(s.display) });
        try out.append(r.a, .{ "position", try r.dashed(s.position) });
        try out.append(r.a, .{ "color", try r.hex(s.color) });
        try out.append(r.a, .{ "background-color", try r.hex(s.background_color) });
        try out.append(r.a, .{ "font-size", try std.fmt.allocPrint(r.a, "{d:.1}px", .{s.font_size}) });
        try out.append(r.a, .{ "font-weight", try std.fmt.allocPrint(r.a, "{d}", .{s.weight}) });
        try out.append(r.a, .{ "drawn-in", if (font / 4 < names.len) names[font / 4] else "a web font" });
        try out.append(r.a, .{ "text-align", try r.dashed(s.text_align) });
        if (id) |i| {
            const b = t.get(@intCast(i));
            try out.append(r.a, .{ "margin", try r.sides(b.margin) });
            try out.append(r.a, .{ "border-width", try r.sides(b.border) });
            try out.append(r.a, .{ "padding", try r.sides(b.padding) });
        }
        if (s.clips()) try out.append(r.a, .{ "overflow", try r.dashed(s.overflow_x) });
        if (s.opacity < 1) try out.append(r.a, .{ "opacity", try std.fmt.allocPrint(r.a, "{d:.2}", .{s.opacity}) });
        if (s.z_index) |z| try out.append(r.a, .{ "z-index", try std.fmt.allocPrint(r.a, "{d}", .{z}) });
        return out.items;
    }

    fn boxes(r: *Run) !Exit {
        var exit: Exit = .ok;
        const l = try r.load(r.args.targets[0].?, &exit) orelse return exit;
        defer l.s.deinit();
        defer l.s.close(l.p);
        try l.s.layout(l.p, r.options(r.args.widths[0]));
        const v = try View.init(r.a, l.p);
        const d = &l.p.doc;
        var j: std.json.Stringify = .{ .writer = r.out };
        try j.beginObject();
        const body = d.find(.body);
        var n = if (body == dom.none) dom.none else d.nextInTree(body, body);
        while (n != dom.none) : (n = d.nextInTree(n, body)) {
            if (d.get(n).kind != .element) continue;
            var path: std.ArrayList(u8) = .empty;
            var at = n;
            while (at != body) : (at = d.get(at).parent) {
                var k: usize = 0;
                var p = d.get(at).prev;
                while (p != dom.none) : (p = d.get(p).prev) k += @intFromBool(d.get(p).kind == .element);
                try path.insertSlice(r.a, 0, try std.fmt.allocPrint(r.a, "{s}{d}{s}", .{ "", k, if (at == n) "" else "/" }));
            }
            try j.objectField(path.items);
            const b = v.rects[n];
            try j.write([4]f32{ b.x, b.y, b.w, b.h });
        }
        try j.endObject();
        return exit;
    }

    // ---- diff -----------------------------------------------------------------------------------

    const Half = struct {
        surface: zr.Surface,
        side: ?Side = null,
        view: ?View = null,
        verdict: describe.Verdict = .{},
    };

    fn half(r: *Run, target: []const u8, w: u32, exit: *Exit) !?Half {
        if (std.ascii.endsWithIgnoreCase(target, ".png")) {
            const bytes = std.Io.Dir.cwd().readFileAlloc(r.io, target, r.gpa, .limited(256 << 20)) catch {
                exit.* = .not_loaded;
                try r.failed(target, "the picture could not be read");
                return null;
            };
            defer r.gpa.free(bytes);
            const i = core.decode.decode(r.gpa, bytes) catch {
                exit.* = .not_loaded;
                try r.failed(target, "it is not a PNG zbrowse can read");
                return null;
            };
            return .{ .surface = i.surface };
        }
        const l = try r.load(target, exit) orelse return null;
        try l.s.layout(l.p, r.options(w));
        const v = describe.judge(l.p);
        return .{
            .surface = try r.draw(l.p, .{ .w = @floatFromInt(w), .h = @max(1, l.p.display.height) }, .{}),
            .side = l,
            .view = try View.init(r.a, l.p),
            .verdict = v,
        };
    }

    fn drop(r: *Run, h: *Half) void {
        h.surface.deinit(r.gpa);
        if (h.side) |l| {
            l.s.close(l.p);
            l.s.deinit();
        }
    }

    fn diff(r: *Run) !Exit {
        var exit: Exit = .ok;
        const k = r.args.scale;
        var before = try r.half(r.args.targets[0].?, r.args.widths[0], &exit) orelse return exit;
        defer r.drop(&before);
        // A picture on one side sets the width of the other.
        var w = r.args.widths[0];
        if (before.side == null) w = @intFromFloat(@round(@as(f32, @floatFromInt(before.surface.width)) / k));
        var after = try r.half(r.args.targets[1].?, w, &exit) orelse return exit;
        defer r.drop(&after);
        if (after.side == null and before.side != null and after.surface.width != before.surface.width) {
            const again: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(after.surface.width)) / k));
            r.drop(&before);
            before = try r.half(r.args.targets[0].?, again, &exit) orelse unreachable;
        }
        if (before.surface.width != after.surface.width) return r.usage("the two pictures have different widths, {d} and {d}", .{ before.surface.width, after.surface.width });

        const d = try compare.pixels(r.a, before.surface, after.surface, r.args.tolerance);
        const elements: []const compare.Change = if (before.view != null and after.view != null) try compare.elements(r.a, &before.view.?, &after.view.?) else &.{};
        const share = 100 * @as(f64, @floatFromInt(d.changed)) / @as(f64, @floatFromInt(@as(u64, d.width) * d.height));
        const bad = if (!before.verdict.ok) before.verdict else after.verdict;
        exit = if (!bad.ok) .cannot_judge else if (d.changed > 0 and share > r.args.max_changed) .found else .ok;
        if (r.args.out) |path| {
            var s = try compare.picture(r.gpa, after.surface, &d);
            defer s.deinit(r.gpa);
            try r.write(path, s);
        }

        const where = struct {
            fn f(h: *const Half, q: Rect, scale: f32) !?dom.NodeId {
                const v = if (h.view) |*x| x else return null;
                const c: Rect = .{ .x = q.x / scale, .y = q.y / scale, .w = q.w / scale, .h = q.h / scale };
                var best: ?dom.NodeId = null;
                var area: f32 = std.math.inf(f32);
                for (v.rects, 0..) |e, i| {
                    // Half a tile of slack: regions are found in tiles of 8 px.
                    if (e.w <= 0 or e.x > c.x + 9 or e.y > c.y + 9 or e.x + e.w < c.x + c.w - 9 or e.y + e.h < c.y + c.h - 9) continue;
                    if (e.w * e.h <= area) {
                        area = e.w * e.h;
                        best = @intCast(i);
                    }
                }
                return best;
            }
        }.f;

        if (r.args.json) {
            var j: std.json.Stringify = .{ .writer = r.out, .options = .{ .whitespace = .indent_1 } };
            try j.beginObject();
            try head(&j, exit);
            if (!bad.ok) {
                try j.objectField("reason");
                try j.write(bad.reason);
            }
            inline for (.{ "changed_pixels", "changed_percent", "width", "height_before", "height_after" }, .{ d.changed, share, d.width, before.surface.height, after.surface.height }) |n, v| {
                try j.objectField(n);
                try j.write(v);
            }
            try j.objectField("regions");
            try j.beginArray();
            for (d.regions) |q| {
                try j.beginObject();
                try j.objectField("box");
                try box(&j, q);
                if (try where(&after, q, k)) |n| {
                    try j.objectField("page_selector");
                    try j.write(try describe.clean(r.a, try after.view.?.selector(n), 300));
                    try j.objectField("line");
                    try j.write(after.view.?.line(n));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.objectField("elements");
            try j.beginArray();
            for (elements) |c| {
                try j.beginObject();
                try j.objectField("change");
                try j.write(c.what);
                try j.objectField("detail");
                try j.write(c.detail);
                try j.objectField("page_selector");
                try j.write(try describe.clean(r.a, c.selector, 300));
                if (c.box.w > 0) {
                    try j.objectField("box");
                    try box(&j, c.box);
                }
                if (c.before.len + c.after.len > 0) {
                    try j.objectField("page_text_before");
                    try j.write(try describe.clean(r.a, c.before, 120));
                    try j.objectField("page_text_after");
                    try j.write(try describe.clean(r.a, c.after, 120));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.endObject();
            try r.out.writeByte('\n');
            return exit;
        }
        if (!bad.ok) try r.out.print("CANNOT JUDGE: {s}.\n", .{bad.reason});
        if (d.changed == 0) {
            try r.out.print("SAME: no pixel differs by more than {d}, {d}x{d}\n", .{ r.args.tolerance, d.width, d.height });
            return exit;
        }
        try r.out.print("{s}: {d:.2}% of pixels in {d} regions, height {d} to {d}, window {d} wide\n", .{ if (exit == .ok) "WITHIN LIMIT" else "CHANGED", share, d.regions.len, before.surface.height, after.surface.height, w });
        if (before.view != null or after.view != null) try r.out.print("{s}\n", .{describe.notice});
        for (elements) |c| {
            try r.out.print("element {s} {s}", .{ c.what, try describe.quoted(r.a, c.selector, 200) });
            if (c.box.w > 0) try r.out.print(" [{d:.0},{d:.0} {d:.0}x{d:.0}]", .{ c.box.x, c.box.y, c.box.w, c.box.h });
            if (c.detail.len > 0) try r.out.print(": {s}", .{c.detail});
            if (c.before.len + c.after.len > 0) try r.out.print(" {s} to {s}", .{ try describe.quoted(r.a, c.before, 60), try describe.quoted(r.a, c.after, 60) });
            try r.out.writeByte('\n');
        }
        for (d.regions) |q| {
            try r.out.print("region  [{d:.0},{d:.0} {d:.0}x{d:.0}]", .{ q.x, q.y, q.w, q.h });
            if (try where(&after, q, k)) |n| try r.out.print(" in {s} line {d}", .{ try describe.quoted(r.a, try after.view.?.selector(n), 200), after.view.?.line(n) });
            try r.out.writeByte('\n');
        }
        return exit;
    }
};

/// Run one command, writing its report to `out`.
pub fn run(gpa: Allocator, io: std.Io, fonts: *core.text.Fonts, command: Command, args_in: Args, out: *std.Io.Writer) !Exit {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var args = args_in;
    if (args.widths.len == 0) args.widths = if (command == .check) &.{ 390, 1280 } else &.{1280};
    var r: Run = .{ .gpa = gpa, .io = io, .a = arena.allocator(), .fonts = fonts, .args = args, .out = out };
    if (args.targets[0] == null) return r.usage("{t} needs a target: a folder, an .html file or an address", .{command});
    if (command == .diff and args.targets[1] == null) return r.usage("diff needs two targets", .{});
    if (command != .diff and args.targets[1] != null) return r.usage("{t} takes one target", .{command});
    return switch (command) {
        .shot => r.shot(),
        .check => r.doCheck(),
        .tree => r.tree(),
        .diff => r.diff(),
        .boxes => r.boxes(),
    };
}

pub const ParseError = error{ Bad, OutOfMemory };

/// Read the options after the command. On `error.Bad`, `problem` says what is wrong.
pub fn parse(a: Allocator, list: []const [:0]const u8, problem: *[]const u8) ParseError!Args {
    var o: Args = .{};
    var n: usize = 0;
    var i: usize = 0;
    while (i < list.len) : (i += 1) {
        const s = list[i];
        if (!std.mem.startsWith(u8, s, "-") or s.len == 1) {
            if (n == 2) {
                problem.* = "too many targets";
                return error.Bad;
            }
            o.targets[n] = s;
            n += 1;
            continue;
        }
        const name = if (std.mem.eql(u8, s, "-o")) "out" else std.mem.trimStart(u8, s, "-");
        const Opt = enum { out, width, height, path, dark, json, full, element, scale, strict, scripts, do, @"external-links", @"no-links", max, tolerance, @"max-changed" };
        const opt = std.meta.stringToEnum(Opt, name) orelse {
            problem.* = try std.fmt.allocPrint(a, "unknown option {s}", .{s});
            return error.Bad;
        };
        switch (opt) {
            .dark => o.dark = true,
            .json => o.json = true,
            .full => o.full = true,
            .strict => o.strict = true,
            .scripts => o.scripts = true,
            .@"external-links" => o.external = true,
            .@"no-links" => o.links = false,
            else => {
                i += 1;
                problem.* = try std.fmt.allocPrint(a, "{s} needs a value in range", .{s});
                if (i >= list.len) return error.Bad;
                const v = list[i];
                switch (opt) {
                    .out => o.out = v,
                    .path => o.path = v,
                    .do => try o.do.append(a, v),
                    .element => o.element = v,
                    .width => {
                        var w: std.ArrayList(u32) = .empty;
                        var it = std.mem.tokenizeScalar(u8, v, ',');
                        while (it.next()) |x| {
                            const px = std.fmt.parseInt(u32, x, 10) catch return error.Bad;
                            if (px < 100 or px > 8000 or w.items.len == 8) return error.Bad;
                            try w.append(a, px);
                        }
                        if (w.items.len == 0) return error.Bad;
                        o.widths = w.items;
                    },
                    .height => o.height = std.fmt.parseInt(u32, v, 10) catch return error.Bad,
                    .max => o.max = std.fmt.parseInt(usize, v, 10) catch return error.Bad,
                    .tolerance => o.tolerance = std.fmt.parseInt(u8, v, 10) catch return error.Bad,
                    .scale => o.scale = std.fmt.parseFloat(f32, v) catch return error.Bad,
                    .@"max-changed" => o.max_changed = std.fmt.parseFloat(f32, v) catch return error.Bad,
                    else => unreachable,
                }
            },
        }
    }
    problem.* = "--scale must be between 0.25 and 4";
    if (!(o.scale >= 0.25 and o.scale <= 4)) return error.Bad;
    problem.* = "--height must be between 100 and 8000";
    if (o.height) |h| if (h < 100 or h > 8000) return error.Bad;
    return o;
}
