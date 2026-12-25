//! Speed: bench TEXT-FILE [NAME-PART]. For each pattern the time to compile it, and megabytes a
//! second for finding all matches, for asking whether there is one (in a text without), for
//! groups, and for a stream in pieces of 64 KiB. The best of several runs counts.

const std = @import("std");
const regex = @import("zig_regex");

const Case = struct { []const u8, []const u8, regex.Options };
const cases = [_]Case{
    .{ "literal", "Sherlock Holmes", .{} },
    .{ "literal-fold", "(?i)Sherlock Holmes", .{} },
    .{ "rare", "zqxjkvbzz", .{} },
    .{ "names", "Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty", .{} },
    .{ "names-fold", "(?i)Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty", .{} },
    .{ "word", "\\w+", .{} },
    .{ "word-unicode", "\\w+", .{ .unicode_perl = true } },
    .{ "ing", "[a-zA-Z]+ing", .{} },
    .{ "near", "Holmes.{0,25}Watson|Watson.{0,25}Holmes", .{} },
    .{ "groups", "(\\w+)\\s+(\\w+)", .{} },
    .{ "email", "[\\w.+-]+@[\\w-]+\\.[\\w.-]+", .{} },
    .{ "letters", "\\pL{8,13}", .{} },
    .{ "lines", "(?m)^.*$", .{} },
    .{ "grow", "(?:a|b|ab)*c{20}(?:x|[a-z])*z{10}", .{} },
};

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The least time of one call, in nanoseconds, over 0.3 s or three calls.
fn best(context: anytype, comptime f: fn (@TypeOf(context)) anyerror!usize) !struct { u64, usize } {
    var least: u64 = std.math.maxInt(u64);
    const start = now();
    var n: usize = 0;
    var count: usize = 0;
    while (n < 3 or now() - start < 300 * std.time.ns_per_ms) : (n += 1) {
        const t = now();
        count = try f(context);
        least = @min(least, now() - t);
    }
    return .{ least, count };
}

const Run = struct {
    gpa: std.mem.Allocator,
    case: Case,
    re: *const regex.Regex,
    s: *regex.Scratch,
    text: []const u8,

    fn compile(r: Run) !usize {
        var re = try regex.compile(r.gpa, r.case[1], r.case[2]);
        re.deinit();
        return 0;
    }
    fn all(r: Run) !usize {
        var it = r.re.iterator(r.s, r.text);
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
    }
    fn groups(r: Run) !usize {
        var it = r.re.iterator(r.s, r.text);
        var g: [8]?regex.Span = undefined;
        var n: usize = 0;
        while (it.nextCaptures(&g)) |_| n += 1;
        return n;
    }
    fn stream(r: Run) !usize {
        var st: regex.Stream = try .init(r.gpa, r.re, .{});
        defer st.deinit();
        var n: usize = 0;
        var at: usize = 0;
        while (at < r.text.len) {
            const k = @min(1 << 16, r.text.len - at);
            try st.push(r.text[at..][0..k]);
            at += k;
            while (try st.next(&.{})) |_| n += 1;
        }
        st.finish();
        while (try st.next(&.{})) |_| n += 1;
        return n;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], gpa, .unlimited);
    std.debug.print("{s:<14}{s:>12}{s:>12}{s:>10}{s:>10}{s:>10}\n", .{ "", "compile us", "matches", "find", "groups", "stream" });
    for (cases) |c| {
        if (args.len > 2 and std.mem.indexOf(u8, c[0], args[2]) == null) continue;
        var re = try regex.compile(gpa, c[1], c[2]);
        defer re.deinit();
        var s: regex.Scratch = try .init(gpa, &re);
        defer s.deinit();
        const r: Run = .{ .gpa = gpa, .case = c, .re = &re, .s = &s, .text = text };
        const compiled = try best(r, Run.compile);
        const all = try best(r, Run.all);
        const groups = try best(r, Run.groups);
        var part = r;
        part.text = text[0..@min(text.len, 1 << 20)];
        const stream = try best(part, Run.stream);
        const mb = struct {
            fn mb(n: usize, ns: u64) f64 {
                return @as(f64, @floatFromInt(n)) * 1000 / @as(f64, @floatFromInt(ns));
            }
        }.mb;
        std.debug.print("{s:<14}{d:>12.1}{d:>12}{d:>10.0}{d:>10.0}{d:>10.0}\n", .{
            c[0], @as(f64, @floatFromInt(compiled[0])) / 1000, all[1], mb(text.len, all[0]), mb(text.len, groups[0]), mb(part.text.len, stream[0]),
        });
    }
}
