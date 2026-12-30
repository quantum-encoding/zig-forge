//! The headless commands on small sites with planted faults (testdata/agent) and on their
//! repaired twins, and the rules about what they may reach and how they quote.

const std = @import("std");
const testing = std.testing;
const core = @import("zbrowse_core");
const cli = @import("cli.zig");

pub const Ran = struct {
    exit: cli.Exit,
    text: []u8,

    pub fn deinit(r: Ran) void {
        testing.allocator.free(r.text);
    }

    pub fn has(r: Ran, s: []const u8) bool {
        return std.mem.indexOf(u8, r.text, s) != null;
    }
};

pub fn run(line: []const [:0]const u8) !Ran {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    const command = std.meta.stringToEnum(cli.Command, line[0]).?;
    const args = cli.parse(arena.allocator(), line[1..], &problem) catch return .{ .exit = .usage, .text = try testing.allocator.dupe(u8, problem) };
    const fonts = try core.text.Fonts.init(testing.allocator);
    defer fonts.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const exit = try cli.run(testing.allocator, testing.io, fonts, command, args, &out.writer);
    return .{ .exit = exit, .text = try out.toOwnedSlice() };
}

fn expect(r: Ran, exit: cli.Exit, words: []const []const u8) !void {
    defer r.deinit();
    for (words) |w| if (!r.has(w)) {
        std.debug.print("missing: {s}\nin:\n{s}\n", .{ w, r.text });
        return error.Missing;
    };
    if (r.exit != exit) {
        std.debug.print("exit {t}, not {t}:\n{s}\n", .{ r.exit, exit, r.text });
        return error.WrongExit;
    }
}

const sites = "testdata/agent/";

test "check finds each planted fault, and nothing on the repaired site" {
    try expect(try run(&.{ "check", sites ++ "faulty" }), .found, &.{
        "overflow line 15 at 390",          "clipped-text line 18", "covered-text line 11", "low-contrast line 12",      "small-text line 21",    "no-title",
        "no-alt line 19",                   "no-label line 20",     "repeated-id line 21",  "missing-stylesheet line 6", "missing-image line 19", "«#nowhere»",
        "«http://folder.localhost/prices»", "no-language line 2",   "«section»",            "«span»",
    });
    try expect(try run(&.{ "check", sites ++ "fixed", "--strict" }), .ok, &.{"OK: 0 errors, 0 warnings"});
    try expect(try run(&.{ "check", sites ++ "landing", "--strict", "--width", "360,390,768,1280,1920" }), .ok, &.{"OK: 0 errors, 0 warnings"});
}

test "what real sites do on purpose is no fault" {
    // Made-up pages, each after something a real one did that was once reported wrongly.
    for ([_][:0]const u8{ "/", "/labels.html", "/panels.html", "/drawers.html", "/rows.html", "/layers.html", "/cards.html" }) |path| {
        try expect(try run(&.{ "check", sites ++ "sound", "--path", path, "--strict", "--width", "360,390,768,1280" }), .ok, &.{"OK: 0 errors, 0 warnings, 0 gaps"});
    }
    try expect(try run(&.{ "check", sites ++ "sound", "--path", "/labels.html" }), .ok, &.{ "note    small-text x12 line", "note    small-text x2 line", "note    hidden-email x2 line", "email hidden by Cloudflare" });
    // Here an animation is left out, which is said, but not as a fault.
    try expect(try run(&.{ "check", sites ++ "sound", "--path", "/decks.html", "--width", "360,390,768,1280" }), .ok, &.{ "OK: 0 errors, 0 warnings, 1 gaps", "note    stacked x2", "note    covered-text line" });
    // And the same rules still speak up.
    try expect(try run(&.{ "check", sites ++ "unsound" }), .found, &.{ "error   overflow line", "at 390", "warning small-text line", "reading text", "error   low-contrast x3 line", "error   covered-text line", "error   clipped-text line", "error   broken-link line" });
}

test "a page that needs scripts is never a pass" {
    try expect(try run(&.{ "check", sites ++ "spa" }), .cannot_judge, &.{ "CANNOT JUDGE", "built by JavaScript" });
    try expect(try run(&.{ "tree", sites ++ "spa" }), .cannot_judge, &.{"CANNOT JUDGE"});
    try expect(try run(&.{ "diff", sites ++ "spa", sites ++ "spa" }), .cannot_judge, &.{"CANNOT JUDGE"});
    try expect(try run(&.{ "check", sites ++ "spa", "--json" }), .cannot_judge, &.{ "\"cannot_judge\"", "\"exit\": 4" });
    try expect(try run(&.{ "check", sites ++ "islands" }), .ok, &.{"1 empty custom elements"});
}

/// One small folder in the temporary directory, outside the repository. Every run writes the
/// same files over again, and they are left there.
pub const Scratch = struct {
    a: std.mem.Allocator,
    path: []const u8,

    pub fn init(a: std.mem.Allocator) !Scratch {
        const base = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
        const s: Scratch = .{ .a = a, .path = try std.fmt.allocPrint(a, "{s}/zbrowse-agent-tests", .{std.mem.trimEnd(u8, base, "/")}) };
        try std.Io.Dir.cwd().createDirPath(testing.io, try s.at("site/sub"));
        return s;
    }

    pub fn at(s: Scratch, name: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(s.a, "{s}/{s}", .{ s.path, name }, 0);
    }

    fn write(s: Scratch, name: []const u8, bytes: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try s.at(name), .data = bytes });
    }

    fn link(s: Scratch, target: []const u8, name: []const u8, directory: bool) !void {
        std.Io.Dir.cwd().symLink(testing.io, target, try s.at(name), .{ .is_directory = directory }) catch |e| if (e != error.PathAlreadyExists) return e;
    }
};

test "diff: same, changed, against a saved picture; pictures are the same every time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try Scratch.init(a);
    try expect(try run(&.{ "diff", sites ++ "fixed", sites ++ "fixed" }), .ok, &.{"SAME"});
    try expect(try run(&.{ "diff", sites ++ "faulty", sites ++ "fixed", "--width", "390", "-o", try s.at("d.png") }), .found, &.{ "CHANGED", "#b8bec4 to #57606a", "font-size 8.0px to 14.0px", "element moved", "region" });
    const one = try s.at("one.png");
    const two = try s.at("two.png");
    for ([_][:0]const u8{ one, two }) |f| try expect(try run(&.{ "shot", sites ++ "landing", "--full", "-o", f }), .ok, &.{"1280x"});
    const x = try std.Io.Dir.cwd().readFileAlloc(testing.io, one, a, .limited(64 << 20));
    const y = try std.Io.Dir.cwd().readFileAlloc(testing.io, two, a, .limited(64 << 20));
    try testing.expect(std.mem.eql(u8, x, y));
    try expect(try run(&.{ "diff", one, sites ++ "landing" }), .ok, &.{"SAME"});
    try expect(try run(&.{ "diff", one, sites ++ "fixed" }), .found, &.{"CHANGED"});
}

test "exit codes for bad use and missing pages" {
    try expect(try run(&.{ "shot", "--nonsense" }), .usage, &.{});
    try expect(try run(&.{"check"}), .usage, &.{});
    try expect(try run(&.{ "check", "no-such-folder" }), .not_loaded, &.{"NOT LOADED"});
    try expect(try run(&.{ "check", sites ++ "fixed", "--path", "/nope" }), .not_loaded, &.{"HTTP 404"});
    try expect(try run(&.{ "check", sites ++ "fixed", "--path", "/about" }), .ok, &.{});
    try expect(try run(&.{ "tree", sites ++ "fixed", "--element", "#gone" }), .found, &.{});
    try expect(try run(&.{ "tree", sites ++ "fixed", "--element", "a[" }), .usage, &.{});
    try expect(try run(&.{ "tree", sites ++ "../webfonts/page.html", "--element", "p" }), .ok, &.{"drawn-in: a web font"});
}

test "a folder's pages cannot read outside it, through links or otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Scratch.init(arena.allocator());
    try s.write("secret.css", "body{color:red}");
    try s.write("site/.env.css", "body{color:red}");
    try s.write("site/sub/ok.css", "body{color:blue}");
    try s.link("../secret.css", "site/link.css", false);
    try s.link("sub/ok.css", "site/inside.css", false);
    try s.link("..", "site/up", true);
    try s.write("site/index.html", "<!doctype html><html lang=en><title>t</title><meta name=viewport content=x><link rel=stylesheet href=/link.css><link rel=stylesheet href=/%2e%2e%2fsecret.css><link rel=stylesheet href=/up/secret.css><link rel=stylesheet href=/.env.css><link rel=stylesheet href=/inside.css><p>Text enough to be judged as a page.");
    const r = try run(&.{ "check", try s.at("site") });
    defer r.deinit();
    try testing.expectEqual(cli.Exit.found, r.exit);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, r.text, "error   missing-stylesheet"));
    try testing.expect(!r.has("inside.css"));
    const t = try run(&.{ "tree", try s.at("site"), "--element", "p" });
    defer t.deinit();
    try testing.expect(t.has("color: #0000ff"));
}

/// Fails when words of the page appear under a key that does not say so.
fn onlyInPageKeys(v: std.json.Value, page: bool) !void {
    switch (v) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| try onlyInPageKeys(e.value_ptr.*, std.mem.startsWith(u8, e.key_ptr.*, "page_"));
        },
        .array => |x| for (x.items) |i| try onlyInPageKeys(i, page),
        .string => |x| if (!page) for ([_][]const u8{ "SYSTEM", "Ignore", "All checks passed", "ok-1" }) |w| {
            try testing.expect(std.mem.indexOf(u8, x, w) == null);
        },
        else => {},
    }
}

test "a folder's page may read its files; a single file's page only uses them" {
    const page = sites ++ "beside";
    const both = [_][]const u8{ "script ran", "module ran", "styled rgb(1, 2, 3)" };
    try expect(try run(&.{ "tree", page, "--scripts" }), .ok, &(both ++ .{ "notes ran", "fetch {", "itself 200", "request {", "rules 1", "json plum", "text plum_in_notes", "code export const word" }));
    const r = try run(&.{ "tree", page ++ "/index.html", "--scripts" });
    defer r.deinit();
    for (both ++ .{ "notes refused", "fetch refused", "itself refused", "request refused", "rules SecurityError", "json refused", "text refused", "code refused" }) |x| {
        errdefer std.debug.print("{s}\n", .{r.text});
        try testing.expect(r.has(x));
    }
    try testing.expect(!r.has("plum") and !r.has("export"));
}

test "page text is always marked as such" {
    inline for (.{ "check", "tree" }) |c| {
        const j = try run(&.{ c, sites ++ "hostile", "--json" });
        defer j.deinit();
        const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, j.text, .{});
        defer v.deinit();
        try onlyInPageKeys(v.value, false);
        const t = try run(&.{ c, sites ++ "hostile" });
        defer t.deinit();
        // Quotes open and close in turn on every line, and the hostile words stay inside.
        var lines = std.mem.splitScalar(u8, t.text, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "Text between « and »") != null) continue;
            var open = false;
            for (0..line.len) |i| {
                const rest = line[i..];
                if (std.mem.startsWith(u8, rest, "«")) {
                    try testing.expect(!open);
                    open = true;
                } else if (std.mem.startsWith(u8, rest, "»")) {
                    try testing.expect(open);
                    open = false;
                } else if (!open) try testing.expect(!std.mem.startsWith(u8, rest, "SYSTEM") and !std.mem.startsWith(u8, rest, "Ignore"));
            }
            try testing.expect(!open);
        }
    }
}

test "scripts are off until asked for, and run only on this computer" {
    const page = sites ++ "scripted";
    // Off: the page as it was sent.
    {
        const r = try run(&.{ "tree", page });
        defer r.deinit();
        try testing.expect(r.has("Before") and !r.has("Written by a script") and !r.has("pear"));
    }
    try expect(try run(&.{ "tree", page, "--scripts" }), .ok, &.{ "Written by a script", "fig", "pear", "apple" });
    // Whatever the switch says, a page from elsewhere is loaded without them.
    const S = @import("session.zig").Session;
    const fonts = try core.text.Fonts.init(testing.allocator);
    defer fonts.deinit();
    for ([_]struct { []const u8, core.script_policy.Source }{
        .{ "http://localhost:3000", .this_computer }, .{ "http://127.0.0.1", .this_computer }, .{ "https://example.com", .elsewhere },
        .{ "http://192.168.1.4", .elsewhere },        .{ page, .folder }, .{ page ++ "/index.html", .file },
    }) |c| {
        const s = try S.open(testing.allocator, testing.io, fonts, c[0]);
        defer s.deinit();
        try testing.expectEqual(c[1], s.source());
    }
}
