//! Whole-program tests: golden pictures of the made-up pages, damaged pages through every
//! stage, a hostile web server, and the browser driven by events.

const std = @import("std");
const testing = std.testing;
const zr = @import("zraster");
const zwin = @import("zwin");
const harness = @import("zraster_testing");
const core = @import("zbrowse_core");
const options = @import("build_options");
const fetch = @import("net/fetch.zig");
const Loader = @import("net/loader.zig").Loader;
const Browser = @import("ui/browser.zig").Browser;
const Page = core.page.Page;

test {
    _ = @import("ui/field.zig");
    _ = @import("ui/pages.zig");
    _ = fetch;
    _ = @import("svg_tests.zig");
    _ = agent;
    _ = frameworks;
    _ = @import("agent/describe.zig");
    _ = @import("agent/compare.zig");
    _ = @import("script/command.zig");
}

const agent = @import("agent/tests.zig");
const frameworks = @import("script/frameworks_tests.zig");

test "headless: only the origin named may be local" {
    const s = try Server.start(testing.io);
    defer s.stop();
    var buf: [200]u8 = undefined;
    // The address given is fine.
    {
        const r = try agent.run(&.{ "tree", try std.fmt.bufPrintSentinel(&buf, "http://127.0.0.1:{d}/ok", .{s.port}, 0) });
        defer r.deinit();
        try testing.expect(r.exit == .ok and r.has("Hello"));
    }
    // The same machine under another name is another origin, and a redirect may not go there.
    {
        const r = try agent.run(&.{ "tree", try std.fmt.bufPrintSentinel(&buf, "http://127.0.0.1:{d}/cross", .{s.port}, 0) });
        defer r.deinit();
        try testing.expect(r.exit == .not_loaded and r.has("NOT LOADED") and !r.has("Hello"));
    }
    // Neither may anything embedded.
    {
        const r = try agent.run(&.{ "check", try std.fmt.bufPrintSentinel(&buf, "http://127.0.0.1:{d}/embeds", .{s.port}, 0) });
        defer r.deinit();
        try testing.expect(r.has("missing-image") and r.has("private_address"));
        try testing.expect(!s.reached.load(.acquire));
    }
}

const page_files = [_][]const u8{ "article", "tables", "broken", "effects", "tailwind", "svg", "stacking", "controls" };

fn readPage(a: std.mem.Allocator, name: []const u8) ![]u8 {
    var b: [100]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&b, "testdata/pages/{s}.html", .{name}), a, .limited(1 << 20));
}

fn scene(comptime name: []const u8, comptime scale: f32, comptime dark: bool) harness.Scene {
    const T = struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            const fonts = try core.text.Fonts.init(a);
            defer fonts.deinit();
            const bytes = try readPage(a, name);
            defer a.free(bytes);
            const p = try Page.init(a, fonts, "https://page.test/", bytes, null);
            defer p.deinit();
            try p.layout(.{ .width = 640, .height = 600, .density = scale, .dark = dark });
            var r: core.render.Renderer = .{ .gpa = a, .fonts = fonts };
            defer r.deinit();
            r.draw(s, &p.display, .{ .scale = scale, .area = s.bounds(), .invert = p.invert, .paper = core.values.Color.hex(if (dark) 0x1c1b22 else 0xffffff) }, &.empty, &.{});
        }
    };
    return .{ .name = name ++ (if (dark) "-dark" else "") ++ (if (scale == 2) "@2x" else "@1x"), .width = @intFromFloat(640 * scale), .height = @intFromFloat(1000 * scale), .render = T.render };
}

test "golden pictures" {
    const scenes = [_]harness.Scene{ scene("article", 1, false), scene("article", 2, false), scene("article", 1, true), scene("tables", 1, false), scene("broken", 1, false), scene("effects", 1, false), scene("effects", 2, false), scene("tailwind", 1, false), scene("svg", 1, false), scene("svg", 1, true), scene("stacking", 1, false), scene("controls", 1, false), scene("controls", 2, false), scene("controls", 1, true) };
    try harness.check(testing.allocator, &scenes, @import("goldens").manifest, options.update_goldens, "goldens");
}

// ---- a page's own fonts -----------------------------------------------------------------------------

test "web fonts: the files a page needs, the nearest weight, and a stand-in until they come" {
    const gpa = testing.allocator;
    const fonts = try core.text.Fonts.init(gpa);
    defer fonts.deinit();
    const html =
        \\<!doctype html><style>
        \\@font-face{font-family:'Harbour Text';font-weight:100 900;src:local('x'),url(old.eot) format('embedded-opentype'),url(v.woff2) format('woff2-variations');unicode-range:U+0000-00FF}
        \\@font-face{font-family:"Harbour Text";font-weight:100 900;src:url(greek.woff2) format('woff2');unicode-range:U+0370-03FF,U+1F??}
        \\@font-face{font-family:Harbour Text;font-style:italic;font-weight:400;src:url(italic.woff)}
        \\@font-face{font-family:Unused;src:url(unused.woff2)}
        \\@font-face{font-family:Two;font-weight:400;src:url(two-400.woff2)} @font-face{font-family:Two;font-weight:700;src:url(two-700.woff2)}
        \\body{font:16px harbour text,sans-serif}.two{font-family:Two;font-weight:600}
        \\</style><p id=a>Hamburg</p><p id=b style="font-weight:700">Hamburg</p><p class=two>Hamburg</p>
    ;
    const p = try Page.init(gpa, fonts, "https://page.test/", html, null);
    defer p.deinit();
    const o: core.page.Options = .{ .width = 600, .height = 400 };
    try p.layout(o);
    const wants = p.takeWants();
    try testing.expectEqual(@as(usize, 2), wants.len);
    try testing.expectEqualStrings("https://page.test/v.woff2", wants[0].url);
    // 600 takes the next heavier face, not the nearer lighter one.
    try testing.expectEqualStrings("https://page.test/two-700.woff2", wants[1].url);
    const fontAt = struct {
        /// The font of the first text, and whether the page brought it.
        fn own(q: *const Page) bool {
            for (q.display.items) |*i| if (i.kind == .text) return core.text.isOwn(i.kind.text.font);
            return false;
        }
    }.own;
    try testing.expect(!fontAt(p));
    const file = try std.Io.Dir.cwd().readFileAlloc(testing.io, "testdata/webfonts/inter-latin-wght-normal.woff2", gpa, .limited(1 << 20));
    defer gpa.free(file);
    try p.giveFont(wants[0].url, file);
    try p.giveFont(wants[1].url, null);
    try p.layout(o);
    try testing.expectEqual(@as(usize, 0), p.takeWants().len);
    var words: [2]f32 = undefined;
    var n: usize = 0;
    for (p.display.items) |*i| if (i.kind == .text and n < 2) {
        words[n] = i.rect.w;
        n += 1;
    };
    // The advances fontTools adds up for the word at 400 and 700, of 2048 to the em; kerning
    // takes off a hair.
    for (words, [2]f32{ 8958, 9282 }) |got, want| try testing.expectApproxEqAbs(want / 2048 * 16, got, 0.6);
    try testing.expect(fontAt(p) and words[1] > words[0]);
}

test "a sticky header stays in sight while its section scrolls past, and leaves with it" {
    const gpa = testing.allocator;
    const fonts = try core.text.Fonts.init(gpa);
    defer fonts.deinit();
    const p = try Page.init(gpa, fonts, "https://page.test/",
        \\<!doctype html><style>body{margin:0}section{height:1000px}header{position:sticky;top:10px;height:40px;background:#f00}
        \\footer{position:sticky;bottom:0;height:20px;background:#00f}</style>
        \\<div style="height:100px"></div><section><header></header></section><section>x</section><footer></footer>
    , null);
    defer p.deinit();
    try p.layout(.{ .width = 100, .height = 300 });
    var s = try zr.Surface.init(gpa, 100, 300);
    defer s.deinit(gpa);
    var r: core.render.Renderer = .{ .gpa = gpa, .fonts = fonts };
    defer r.deinit();
    // Scrolled by, and the row the red header then starts on: where it is, held 10 px from the
    // top, then pushed out with its section, which ends at 1100.
    for ([_][2]i32{ .{ 0, 100 }, .{ 60, 40 }, .{ 200, 10 }, .{ 1040, 10 }, .{ 1055, 5 }, .{ 1080, -20 } }) |c| {
        r.draw(s, &p.display, .{ .y = @floatFromInt(c[0]), .area = s.bounds() }, &.empty, &.{});
        for (0..280) |y| {
            const at: i32 = @intCast(y);
            try testing.expectEqual(at >= c[1] and at < c[1] + 40, s.get(50, @intCast(y)) == 0xffff0000);
        }
        // The footer is 2100 px down and stays at the foot of the window.
        try testing.expectEqual(@as(u32, 0xff0000ff), s.get(50, 290));
        try testing.expect(s.get(50, 279) != 0xff0000ff);
    }
}

// ---- damaged pages ---------------------------------------------------------------------------------

const scraps = [_][]const u8{
    "<style>*:has(* *:not(:has(~ b))){text-decoration:wavy underline 1e9px;text-underline-offset:-1e9px}</style>", "<style>*{text-decoration:dotted underline .0001px;border-inline:9px solid;grid-auto-columns:1fr 1e9px}</style>",
    "<style>@font-face{font-family:x;src:url(data:font/woff2;base64,d09GMgABAAAAAA==);unicode-range:U+??????-1,U+0-10FFFF,U+Z}*{font-family:x}</style>",
    "<svg viewBox='0 0 9 9'><use href='#bell'/></svg>", "<style>*{fill:url(#a) red;stroke:context-fill;stroke-width:9%;marker:url(#arrow)}</style>", "<img src='data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22><circle r=%229%22/></svg>'>",
    "<style>*{container:x/inline-size;width:50cqw}@container x (width>9px){*{container-type:size;height:3cqmax}}</style>", "<style>@container (((not (width<1cqw)){b{@container y{color:red}}}</style>",
    "<style>*{mix-blend-mode:luminosity;isolation:isolate}</style>", "<style>*{mask:url(data:image/svg+xml,%3Csvg/%3E) 0 0/3px}</style>",
    "<table>",      "</table>",     "<div style='float:left;width:50%'>", "<b>",           "</p>",         "<li>",
    "<svg><g>",     "<select>",     "<template>",                         "<!--",          "]]>",          "<style>*{display:flex}</style>",
    "<style>*{display:grid;grid-template-columns:repeat(200,1fr)}</style>", "<style>*{position:absolute}</style>", "<style>*{width:1e9em;margin:-1e9px}</style>",
    "<style>a b c d e *{color:red}</style>", "<style>:not(:is(*)){}</style>", "<style>*{display:inline-block;padding:9%}</style>",
    "<td colspan=99999 rowspan=99999>", "&#x110000;", "\x00", "\xff\xfe", "{", "}", "calc(((((", "var(--x)", "<br clear=all>", "<h1 style=--x:var(--x)>",
    "<style>*{transform:translate(-50%,1e9px);box-shadow:0 0 99px 9px red;border-radius:50%}</style>", "<img src=x width=30 height=30 style='border-radius:9px'>",
    "<style>*{transform:rotate(9deg) scale(1.2)}</style>", "<style>*{filter:blur(30px)}</style>", "<style>*{mask:linear-gradient(red,#0000);opacity:.9}</style>",
    "<style>*{backdrop-filter:blur(9px);border-radius:9px;overflow:hidden}</style>", "<style>*{position:sticky;top:1px;bottom:1px}</style>", "<style>*{clip-path:circle(1e9px at 1e9% 0)}</style>",
    "<style>*{text-shadow:0 0 50px red,1px 1px,0 0 9px}</style>", "<style>*{background:repeating-conic-gradient(red 0 1px,blue 2px) 0 0/1px 1px}</style>", "<style>*{transform:matrix(1e9,1,1,1e-9,1e9,0)}</style>",
    "<style>*{background-clip:text;-webkit-line-clamp:1;text-overflow:ellipsis;overflow:hidden}</style>", "<style>*{scale:0}</style>", "@property --x{initial-value:var(--x)}",
    "<style>*{display:table-cell;border:3px double;overflow:auto}</style>", "<img width=99999 height=99999 alt=x>", "<style>*::before{content:counters(x,'.') open-quote}</style>",
};

test "damaged pages go through every stage" {
    const T = struct {
        fn run(failed: *bool) void {
            all() catch |e| {
                std.debug.print("damaged pages: {t}\n", .{e});
                failed.* = true;
            };
        }
        fn all() !void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const fonts = try core.text.Fonts.init(testing.allocator);
            defer fonts.deinit();
            var s = try zr.Surface.init(testing.allocator, 400, 300);
            defer s.deinit(testing.allocator);
            var prng = std.Random.DefaultPrng.init(options.seed);
            const r = prng.random();
            var slowest: i96 = 0;
            for (0..options.rounds) |round| {
                const good = try readPage(testing.allocator, page_files[round % page_files.len]);
                var bad: std.ArrayList(u8) = .empty;
                defer bad.deinit(testing.allocator);
                try bad.appendSlice(testing.allocator, good);
                testing.allocator.free(good);
                for (0..r.uintLessThan(usize, 12) + 1) |_| {
                    const at = r.uintLessThan(usize, bad.items.len);
                    switch (r.uintLessThan(u8, 4)) {
                        0 => bad.items[at] = r.int(u8),
                        1 => try bad.insertSlice(testing.allocator, at, scraps[r.uintLessThan(usize, scraps.len)]),
                        2 => bad.replaceRangeAssumeCapacity(at, @min(bad.items.len - at, r.uintLessThan(usize, 40)), ""),
                        else => {
                            const piece = try a.dupe(u8, bad.items[at..][0..@min(bad.items.len - at, r.uintLessThan(usize, 200))]);
                            for (0..r.uintLessThan(usize, 20)) |_| try bad.insertSlice(testing.allocator, at, piece);
                        },
                    }
                    if (bad.items.len < 10) break;
                }
                const start = std.Io.Timestamp.now(testing.io, .awake);
                const p = try Page.init(testing.allocator, fonts, "https://page.test/", bad.items, null);
                defer p.deinit();
                try p.layout(.{ .width = 100 + r.float(f32) * 1200, .height = 600, .dark = r.boolean() });
                var painter: core.render.Renderer = .{ .gpa = testing.allocator, .fonts = fonts, .pictures = p.pictures() };
                defer painter.deinit();
                painter.draw(s, &p.display, .{ .scale = 0.5 + r.float(f32) * 2, .y = r.float(f32) * 500, .area = s.bounds(), .invert = p.invert }, &.empty, &.{});
                {
                    // The checker reads the same damaged page.
                    const describe = @import("agent/describe.zig");
                    const check = @import("agent/check.zig");
                    var notes = std.heap.ArenaAllocator.init(testing.allocator);
                    defer notes.deinit();
                    const view = try describe.View.init(notes.allocator(), p);
                    var found: std.ArrayList(check.Finding) = .empty;
                    var c: check.Checker = .{ .a = notes.allocator(), .v = &view, .width = p.options.width, .bit = 1, .out = &found };
                    try c.layout();
                    try c.document();
                    for (found.items) |x| _ = try describe.quoted(notes.allocator(), x.page_text, 80);
                    _ = describe.judge(p);
                }
                const took = start.durationTo(std.Io.Timestamp.now(testing.io, .awake)).nanoseconds;
                slowest = @max(slowest, took);
                if (took > 20 * std.time.ns_per_s) {
                    std.debug.print("round {d} took {d} ms\n", .{ round, @divTrunc(took, std.time.ns_per_ms) });
                    return error.TooSlow;
                }
            }
            std.debug.print("damaged pages: {d} rounds, slowest {d} ms\n", .{ options.rounds, @divTrunc(slowest, std.time.ns_per_ms) });
        }
    };
    var failed = false;
    const t = try std.Thread.spawn(.{ .stack_size = 256 << 20 }, T.run, .{&failed});
    t.join();
    try testing.expect(!failed);
}

// ---- a hostile server --------------------------------------------------------------------------------

const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(bool) = .init(false),
    /// Something asked for `/reached.png`, which no test should let happen.
    reached: std.atomic.Value(bool) = .init(false),

    fn start(io: std.Io) !*Server {
        const s = try testing.allocator.create(Server);
        const at = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        s.* = .{ .io = io, .listener = try at.listen(io, .{}), .port = 0 };
        s.port = s.listener.socket.address.ip4.port;
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        // A connection lets the accept loop see the flag. On a busy machine one may fail, so
        // keep knocking until the loop has ended.
        const at = s.listener.socket.address;
        while (!s.ended.load(.acquire)) {
            if (at.connect(s.io, .{ .mode = .stream })) |c| c.close(s.io) else |_| {}
            s.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        s.thread.join();
        s.listener.deinit(s.io);
        testing.allocator.destroy(s);
    }

    fn run(s: *Server) void {
        defer s.ended.store(true, .release);
        while (!s.stopping.load(.acquire)) {
            const c = s.listener.accept(s.io) catch return;
            defer c.close(s.io);
            s.serve(c) catch {};
        }
    }

    fn serve(s: *Server, c: std.Io.net.Stream) !void {
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var r = c.reader(s.io, &in);
        var w = c.writer(s.io, &out);
        const o = &w.interface;
        const line = try r.interface.takeDelimiterInclusive('\n');
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        _ = it.next();
        var path_buf: [200]u8 = undefined;
        const got = it.next() orelse return;
        const path = path_buf[0..@min(got.len, path_buf.len)];
        @memcpy(path, got[0..path.len]);
        while (true) {
            const h = try r.interface.takeDelimiterInclusive('\n');
            if (h.len <= 2) break;
        }
        const eql = std.mem.eql;
        if (eql(u8, path, "/ok")) {
            try o.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: 49\r\n\r\n<title>Fine</title><p>Hello <a href=/next>next</a>");
        } else if (eql(u8, path, "/next")) {
            try o.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: 13\r\n\r\nsecond <b>one");
        } else if (eql(u8, path, "/silent")) {
            try s.io.sleep(.{ .nanoseconds = 900 * std.time.ns_per_ms }, .awake);
        } else if (eql(u8, path, "/drip") or eql(u8, path, "/endless")) {
            try o.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n");
            const chunk: [4096]u8 = @splat('x');
            while (!s.stopping.load(.acquire)) {
                if (eql(u8, path, "/drip")) {
                    try o.writeByte('x');
                    try o.flush();
                    try s.io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake);
                } else try o.writeAll(&chunk);
            }
        } else if (eql(u8, path, "/headers")) {
            try o.writeAll("HTTP/1.1 200 OK\r\n");
            const big: [1000]u8 = @splat('h');
            for (0..2000) |i| try o.print("X-{d}: {s}\r\n", .{ i, big });
            try o.writeAll("\r\n");
        } else if (eql(u8, path, "/loop")) {
            try redirect(o, "/loop");
        } else if (eql(u8, path, "/to-file")) {
            try redirect(o, "file:///etc/passwd");
        } else if (eql(u8, path, "/to-script")) {
            try redirect(o, "javascript:alert(1)");
        } else if (eql(u8, path, "/short")) {
            try o.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5000\r\nConnection: close\r\n\r\ncut");
        } else if (eql(u8, path, "/garbage")) {
            try o.writeAll("\x00\x01\x02 this is not HTTP\r\n\r\n");
        } else if (eql(u8, path, "/bomb")) {
            const z = try std.Io.Dir.cwd().readFileAlloc(s.io, "testdata/bomb.gz", testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(z);
            try o.print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n", .{z.len});
            try o.writeAll(z);
        } else if (eql(u8, path, "/file")) {
            try o.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=run.sh\r\nConnection: close\r\nContent-Length: 4\r\n\r\nrm x");
        } else if (eql(u8, path, "/cross")) {
            var b: [80]u8 = undefined;
            try redirect(o, try std.fmt.bufPrint(&b, "http://localhost:{d}/ok", .{s.port}));
        } else if (eql(u8, path, "/reached.png")) {
            s.reached.store(true, .release);
        } else if (eql(u8, path, "/embeds")) {
            var b: [200]u8 = undefined;
            const body = try std.fmt.bufPrint(&b, "<p>Words on a page.</p><img alt=x src=http://localhost:{d}/reached.png>", .{s.port});
            try o.print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        } else if (eql(u8, path, "/links")) {
            const body = "<a href=javascript:alert(1)>j</a> <a href=file:///etc/passwd>f</a> <a href=data:text/html,x>d</a><img src=file:///etc/hosts><link rel=stylesheet href=file:///x.css>";
            try o.print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        }
        try o.flush();
    }

    fn redirect(o: *std.Io.Writer, to: []const u8) !void {
        try o.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{to});
    }
};

test "a hostile server is refused, cut off or timed out" {
    const s = try Server.start(testing.io);
    defer s.stop();
    var strict: fetch.Strict = .{};
    defer strict.deinit(testing.allocator);
    var f = fetch.Fetcher.init(testing.allocator, testing.io, &strict);
    defer f.deinit();
    f.time_limit = 5 * std.time.ns_per_s;
    const cases = .{
        .{ "/silent", fetch.Failure.timeout }, .{ "/drip", .timeout },          .{ "/endless", .too_large },
        .{ "/headers", .bad_response },        .{ "/loop", .redirect_loop },    .{ "/to-file", .refused_scheme },
        .{ "/to-script", .refused_scheme },    .{ "/short", .bad_response },    .{ "/garbage", .bad_response },
        .{ "/bomb", .too_large },
    };
    inline for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var buf: [100]u8 = undefined;
        f.time_limit = if (c[1] == fetch.Failure.timeout) 300 * std.time.ns_per_ms else 20 * std.time.ns_per_s;
        const r = f.fetch(arena.allocator(), .{ .url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}{s}", .{ s.port, c[0] }), .trusted = true });
        if (r != .failed or r.failed != c[1]) {
            std.debug.print("{s}: want {t}, got {s}\n", .{ c[0], c[1], if (r == .failed) @tagName(r.failed) else "a page" });
            return error.WrongAnswer;
        }
    }
    // A page on the public web may not reach this machine, under any spelling of it.
    inline for (.{ "http://127.0.0.1:{d}/ok", "http://localhost:{d}/ok", "http://0x7f.1:{d}/ok", "http://[::1]:{d}/ok", "http://2130706433:{d}/ok" }) |form| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var buf: [100]u8 = undefined;
        const r = f.fetch(arena.allocator(), .{ .url = try std.fmt.bufPrint(&buf, form, .{s.port}) });
        try testing.expect(r == .failed and r.failed == .private_address);
    }
}

// ---- the browser, by its events -----------------------------------------------------------------------

const Rig = struct {
    b: *Browser,
    loader: *Loader,
    fonts: *core.text.Fonts,
    clip: std.ArrayList(u8) = .empty,
    closed: bool = false,
    dark: bool = false,

    const vtable: zwin.Window.VTable = .{ .requestFrame = nothing, .damage = damage, .close = close, .wake = nothing, .setTitle = title, .setCursor = cursor, .setRenderScale = renderScale, .readClipboard = read, .writeClipboard = write, .isDark = isDark };
    fn isDark(p: *anyopaque) bool {
        return self(p).dark;
    }
    fn nothing(_: *anyopaque) void {}
    fn damage(_: *anyopaque, _: zr.Rect) void {}
    fn title(_: *anyopaque, _: []const u8) void {}
    fn cursor(_: *anyopaque, _: zwin.Cursor) void {}
    fn renderScale(_: *anyopaque, _: f32) void {}
    fn self(p: *anyopaque) *Rig {
        return @ptrCast(@alignCast(p));
    }
    fn close(p: *anyopaque) void {
        self(p).closed = true;
    }
    fn read(p: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        return try a.dupe(u8, self(p).clip.items);
    }
    fn write(p: *anyopaque, s: []const u8) void {
        self(p).clip.clearRetainingCapacity();
        self(p).clip.appendSlice(testing.allocator, s) catch {};
    }

    fn window(r: *Rig) zwin.Window {
        return .{ .ptr = r, .vtable = &vtable };
    }

    fn press(r: *Rig, s: u32, mods: zwin.Mods) !void {
        try r.b.event(r.window(), .{ .key = .{ .sym = s, .mods = mods } });
    }

    fn click(r: *Rig, x: f32, y: f32) !void {
        try r.b.event(r.window(), .{ .button = .{ .x = x, .y = y, .pressed = true } });
        try r.b.event(r.window(), .{ .button = .{ .x = x, .y = y, .pressed = false } });
    }

    fn wait(r: *Rig) !void {
        for (0..2000) |_| {
            _ = try r.b.pump();
            if (!r.b.loading and r.loader.busy() == 0) return;
            try testing.io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake);
        }
        return error.StillLoading;
    }

    fn shows(r: *Rig, words: []const u8) !void {
        for (r.b.page.?.display.items) |*i| if (i.kind == .text and std.mem.indexOf(u8, i.kind.text.s, words) != null) return;
        std.debug.print("not on the page: {s}\n", .{words});
        return error.NotShown;
    }
};

test "the bars follow the system's shade and light pages are left alone, until the user picks" {
    const s = try Server.start(testing.io);
    defer s.stop();
    const fonts = try core.text.Fonts.init(testing.allocator);
    defer fonts.deinit();
    const loader = try Loader.init(testing.allocator, testing.io, .{ .ctx = undefined, .call = struct {
        fn f(_: *anyopaque) void {}
    }.f });
    defer loader.deinit();
    const b = try Browser.init(testing.allocator, fonts, loader);
    defer b.deinit();
    var r: Rig = .{ .b = b, .loader = loader, .fonts = fonts, .dark = true };
    defer r.clip.deinit(testing.allocator);
    const w = r.window();
    try b.event(w, .{ .resize = .{ .width = 400, .height = 300, .scale = 1 } });
    var buf: [64]u8 = undefined;
    try b.openTyped(try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/ok", .{s.port}));
    try r.wait();
    var picture = try zr.Surface.init(testing.allocator, 400, 300);
    defer picture.deinit(testing.allocator);
    const Seen = struct {
        fn f(x: *Browser, p: zr.Surface) [2]u32 {
            x.paint(p, 1);
            return .{ p.get(200, 2) & 0xffffff, p.get(200, 250) & 0xffffff };
        }
    };
    // The page says nothing of dark, so it stays white under dark bars.
    try testing.expectEqual([2]u32{ 0x2a2931, 0xffffff }, Seen.f(b, picture));
    r.dark = false;
    try b.event(w, .leave);
    try testing.expectEqual([2]u32{ 0xf3f3f6, 0xffffff }, Seen.f(b, picture));
    // Picked here, dark turns the page too, and the system no longer matters.
    try b.toggleDark();
    try b.event(w, .leave);
    const own = Seen.f(b, picture);
    try testing.expect(own[0] == 0x2a2931 and own[1] != 0xffffff);
}

test "typing an address, following a link, back, find, copy, refused links" {
    const s = try Server.start(testing.io);
    defer s.stop();
    var rig: Rig = .{ .fonts = try core.text.Fonts.init(testing.allocator), .b = undefined, .loader = undefined };
    defer rig.fonts.deinit();
    defer rig.clip.deinit(testing.allocator);
    rig.loader = try Loader.init(testing.allocator, testing.io, .{ .ctx = &rig, .call = Rig.nothing });
    defer rig.loader.deinit();
    const b = try Browser.init(testing.allocator, rig.fonts, rig.loader);
    defer b.deinit();
    rig.b = b;
    const cmd: zwin.Mods = if (@import("builtin").os.tag == .macos) .{ .super = true } else .{ .ctrl = true };
    try b.event(rig.window(), .{ .resize = .{ .width = 800, .height = 600, .scale = 1 } });
    try b.openHome();
    var buf: [100]u8 = undefined;
    try b.event(rig.window(), .{ .key = .{ .sym = zwin.sym.none, .text = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/ok", .{s.port}) } });
    try rig.press(zwin.sym.@"return", .{});
    try rig.wait();
    try rig.shows("Hello");
    try testing.expectEqualStrings("Fine", b.page.?.title);
    try testing.expect(b.security == .local);

    // Click the link where it was drawn.
    const link = for (b.page.?.display.items) |*i| {
        if (i.kind == .text and std.mem.eql(u8, i.kind.text.s, "next")) break i.rect;
    } else return error.NoLink;
    try rig.click(link.x + 4, link.y + 5 + 44);
    try rig.wait();
    try rig.shows("second <b>one");
    try rig.press('[', cmd);
    try rig.wait();
    try rig.shows("Hello");
    try rig.press(']', cmd);
    try rig.wait();
    try rig.shows("second");

    try testing.expectEqual(@as(usize, 1), try b.findText("SECOND"));
    try testing.expectEqual(@as(usize, 0), try b.findText("third"));
    try rig.press(zwin.sym.escape, .{});
    try rig.press('a', cmd);
    try rig.press('c', cmd);
    try testing.expectEqualStrings("second <b>one", std.mem.trim(u8, rig.clip.items, "\n"));

    // A download is described, not kept; refused links stay put.
    try b.openTyped(try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/file", .{s.port}));
    try rig.wait();
    try rig.shows("does not download");
    try b.openTyped(try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/links", .{s.port}));
    try rig.wait();
    const p = b.page.?;
    try testing.expectEqual(@as(usize, 0), p.images.count());
    try testing.expectEqual(@as(usize, 0), p.sheets.items.len);
    for (p.doc.nodes.items, 0..) |*n, id| if (n.kind == .element and n.tag == .a) {
        try testing.expect((try p.linkAt(@intCast(id))).?.url == null);
        try b.follow(@intCast(id));
        try testing.expect(!b.loading and b.notice.items.len > 0);
    };
    inline for (.{ "file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "http://", "not an address" }) |bad| {
        try b.openTyped(bad);
        try testing.expect(!b.loading and b.security == .internal);
    }
    // Zoom and the dark switch lay the page out again and leave it drawable.
    var surface = try zr.Surface.init(testing.allocator, 800, 600);
    defer surface.deinit(testing.allocator);
    try rig.press('=', cmd);
    try rig.press('d', cmd);
    b.paint(surface, 1);
    try rig.press('w', cmd);
    try testing.expect(rig.closed);
}
