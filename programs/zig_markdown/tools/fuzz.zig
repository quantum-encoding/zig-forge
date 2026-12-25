//! Made-up and damaged documents: fuzz SECONDS SEED [FILE]...
//!
//! Documents are random pieces of syntax, random bytes, and damaged parts of the FILEs.
//! Everything in check.zig has to hold for each, and `Limited` bounds the memory. All
//! memory, the document's too, ends directly before a page that faults when touched, or
//! starts directly after one. Prints a document that fails.

const std = @import("std");
const md = @import("markdown");
const check = @import("check.zig");
const guard = @import("guard");

const pieces = [_][]const u8{
    "a",               "b c",               " ",                               "  ",                    "    ",                         "\t",             "\n",             "\n\n",       "\r\n",    "\r",
    "*",               "**",                "***",                             "_",                     "__",                           "`",              "``",             "```\n",      "~~~",     "~",
    "~~",              "[",                 "]",                               "(",                     ")",                            "![",             "](",             "](/u)",      "[a]",     "\n[a]: /u 't'\n",
    "[]",              "<",                 ">",                               "> ",                    "- ",                           "* ",             "1. ",            "2) ",        "\n---\n", "\n===\n",
    "# ",              "#",                 "\\",                              "&amp;",                 "&#x202e;",                     "&#27;",          "&#0;",           "&nGt;",      "&",       ";",
    "<div>\n",         "</div>",            "<b>",                             "</b>",                  "<i>",                          "</i>",           "<script>",       "</script>",  "<!--",    "-->",
    "<?",              "?>",                "<!X",                             "<![CDATA[",             "]]>",                          "<http://a>",     "<a@b.c>",        "\"",         "'",       "|",
    "|-|-|\n",         "\n-|-\n",           " | ",                             "|a|b|\n",               ":-:",                          "\\|",            "[ ] ",           "[x] ",       "www.a.b", "http://a.b/",
    "a@b.c",           "xmpp:a@b.c",        "www.",                            "@",                     "://",                          ".",              "\u{202e}",       "\u{2066}",   "\u{5d0}", "\u{e9}",
    "\u{4e2d}",        "\u{301}",           "\u{1f600}",                       "\u{feff}",              "\u{2028}",                     "\u{9b}",         "\x1b[31m",       "\x00",       "\xff",    "\xe2\x80",
    "](javascript:a)", "](java\nscript:a)", "<a href=\"javascript&colon;a\">", "<img src=x onerror=a>", "<a href='&#106;avascript:a'>", "<td colspan=2>", "<details open>", "</details>", "<style>", "<table>",
    "</p>",            "</li>",             "</a>",                            "<svg>",                 "<a title=\"'>\">",             "\x07",           "\x7f",
    "[^a]", "[^a]: ", "[^b]", "\n[^b]:\n    ", "[^", "![^A]",
};

const Limited = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    max: usize,

    fn allocator(l: *Limited) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, r: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(p));
        if (l.used + n > l.max) @panic("more memory than allowed");
        l.used += n;
        return l.child.rawAlloc(n, a, r);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn free(p: *anyopaque, b: []u8, a: std.mem.Alignment, r: usize) void {
        const l: *Limited = @ptrCast(@alignCast(p));
        l.used -= b.len;
        l.child.rawFree(b, a, r);
    }
};

/// The document at hand, for a crash.
var current: []const u8 = "";

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, address: ?usize) noreturn {
        std.debug.print("document: \"{f}\"\n", .{std.ascii.hexEscape(current, .lower)});
        std.debug.defaultPanic(message, address);
    }
}.call);

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return 2;
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const random = prng.random();
    const gpa = init.gpa;
    var files: std.ArrayList([]const u8) = .empty;
    for (args[3..]) |name| try files.append(init.arena.allocator(), try std.Io.Dir.cwd().readFileAlloc(init.io, name, init.arena.allocator(), .limited(1 << 26)));

    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    const start = std.Io.Timestamp.now(init.io, .awake);
    var n: usize = 0;
    while (start.untilNow(init.io, .awake).toSeconds() < seconds) : (n += 1) {
        s.clearRetainingCapacity();
        switch (random.uintLessThan(u8, 10)) {
            0 => for (0..random.uintLessThan(usize, 200)) |_| try s.append(gpa, random.int(u8)),
            1...3 => if (files.items.len > 0) {
                const f = files.items[random.uintLessThan(usize, files.items.len)];
                const from = random.uintLessThan(usize, f.len);
                try s.appendSlice(gpa, f[from..][0..@min(f.len - from, random.uintLessThan(usize, 1500))]);
                for (0..random.uintLessThan(usize, 12)) |_| {
                    const at = random.uintAtMost(usize, s.items.len);
                    const x = pieces[random.uintLessThan(usize, pieces.len)];
                    try s.replaceRange(gpa, at, @min(s.items.len - at, random.uintLessThan(usize, 4)), x);
                }
            },
            else => for (0..random.uintLessThan(usize, 60)) |_| {
                const x = pieces[random.uintLessThan(usize, pieces.len)];
                for (0..if (random.uintLessThan(u8, 20) == 0) random.uintLessThan(usize, 50) else 1) |_| try s.appendSlice(gpa, x);
            },
        }
        const at_end = random.boolean();
        var limited: Limited = .{ .child = if (at_end) guard.Place.end.allocator() else guard.Place.start.allocator(), .max = 200_000 + 1000 * s.items.len };
        const a = limited.allocator();
        const source = try a.dupe(u8, s.items);
        current = s.items;
        const options: md.Options = switch (random.uintLessThan(u8, 6)) {
            0 => .commonmark,
            1 => .gfm,
            else => .github,
        };
        const width = random.intRangeAtMost(usize, 10, 100);
        check.all(a, source, options, width) catch |e| {
            // Without what is not needed to fail in the same way.
            var size = s.items.len;
            while (size > 0) : (size /= 2) {
                var at: usize = 0;
                while (at + size <= s.items.len) {
                    const less = try std.mem.concat(gpa, u8, &.{ s.items[0..at], s.items[at + size ..] });
                    defer gpa.free(less);
                    if (check.all(gpa, less, options, width)) |_| at += 1 else |x| if (x == e) {
                        s.clearRetainingCapacity();
                        try s.appendSlice(gpa, less);
                    } else {
                        at += 1;
                    }
                }
            }
            std.debug.print("{s}, width {d}: \"{f}\"\n", .{ @errorName(e), width, std.ascii.hexEscape(s.items, .lower) });
            return 1;
        };
        a.free(source);
        if (limited.used != 0) @panic("memory is not freed");
    }
    std.debug.print("{d} documents\n", .{n});
    return 0;
}
