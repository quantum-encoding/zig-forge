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
    _ = @import("agent/describe.zig");
    _ = @import("agent/compare.zig");
}

const agent = @import("agent/tests.zig");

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

const page_files = [_][]const u8{ "article", "tables", "broken", "effects", "tailwind", "svg" };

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
    const scenes = [_]harness.Scene{ scene("article", 1, false), scene("article", 2, false), scene("article", 1, true), scene("tables", 1, false), scene("broken", 1, false), scene("effects", 1, false), scene("effects", 2, false), scene("tailwind", 1, false), scene("svg", 1, false), scene("svg", 1, true) };
    try harness.check(testing.allocator, &scenes, @import("goldens").manifest, options.update_goldens, "goldens");
}

// ---- damaged pages ---------------------------------------------------------------------------------

const scraps = [_][]const u8{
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
        // One last connection lets the accept loop see the flag.
        const at = std.Io.net.IpAddress.parseIp4("127.0.0.1", s.port) catch return;
        if (at.connect(s.io, .{ .mode = .stream })) |c| c.close(s.io) else |_| {}
        s.thread.join();
        s.listener.deinit(s.io);
        testing.allocator.destroy(s);
    }

    fn run(s: *Server) void {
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

    const vtable: zwin.Window.VTable = .{ .requestFrame = nothing, .damage = damage, .close = close, .wake = nothing, .setTitle = title, .setCursor = cursor, .setRenderScale = renderScale, .readClipboard = read, .writeClipboard = write };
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
