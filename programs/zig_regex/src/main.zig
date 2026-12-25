//! zrx: finds, counts and replaces what a pattern matches.

const std = @import("std");
const regex = @import("zig_regex");
const Io = std.Io;

const usage =
    \\usage: zrx [OPTION]... PATTERN [FILE]...
    \\       zrx [OPTION]... -e PATTERN [-e PATTERN]... [FILE]...
    \\Prints what the pattern matches in the files, or in the standard input.
    \\
    \\  -e PATTERN  a pattern; of several the first is preferred
    \\  -r TEXT     print the input with matches replaced; \1 is a group, \0 the match
    \\  -g          print groups after each match, separated by tabs
    \\  -b          print places, START-END in bytes, and not the text
    \\  -c          print only the number of matches
    \\  -q          print nothing, only exit with 0 or 1
    \\  -i -m -s -U the flags of (?imsU)
    \\  -L          the longest of the leftmost matches
    \\  -P          POSIX extended syntax
    \\  -F          the pattern is only text
    \\  -u          \d \s \w \b as Unicode has them
    \\  -B          bytes, not UTF-8
    \\
    \\With -b, -c and -q alone the input may be of any size. Exit status: 0 when something
    \\matched, 1 when nothing did, 2 for an error.
    \\
;

const Mode = enum { text, places, count, quiet, replace };

const Tool = struct {
    io: Io,
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    err: *Io.Writer,

    fn fail(t: Tool, comptime format: []const u8, args: anytype) u8 {
        t.out.flush() catch {};
        t.err.print("zrx: " ++ format ++ "\n", args) catch {};
        t.err.flush() catch {};
        return 2;
    }
};

pub fn main(init: std.process.Init) !u8 {
    var out_buffer: [1 << 14]u8 = undefined;
    var err_buffer: [1 << 10]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const t: Tool = .{ .io = init.io, .gpa = init.gpa, .out = &out.interface, .err = &err.interface };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const status = run(t, init.arena.allocator(), args[1..]) catch |e| switch (e) {
        // Nobody reads any more.
        error.WriteFailed => return if (out.err != null and out.err.? == error.BrokenPipe) 0 else 2,
        else => return t.fail("{t}", .{e}),
    };
    out.interface.flush() catch return 2;
    return status;
}

fn run(t: Tool, arena: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var patterns: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var o: regex.Options = .{};
    var mode: Mode = .text;
    var groups = false;
    var with: []const u8 = "";
    var i: usize = 0;
    var only_files = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (only_files or a.len < 2 or a[0] != '-') {
            try files.append(arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            only_files = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--help")) {
            try t.out.writeAll(usage);
            return 0;
        }
        for (a[1..], 2..) |c, next| switch (c) {
            'e', 'r' => {
                const value = if (next < a.len) a[next..] else blk: {
                    i += 1;
                    if (i == args.len) return t.fail("-{c} takes an argument", .{c});
                    break :blk args[i];
                };
                if (c == 'e') try patterns.append(arena, value) else {
                    mode = .replace;
                    with = value;
                }
                break;
            },
            'g' => groups = true,
            'b' => mode = .places,
            'c' => mode = .count,
            'q' => mode = .quiet,
            'i' => o.case_insensitive = true,
            'm' => o.multi_line = true,
            's' => o.dot_newline = true,
            'U' => o.swap_greed = true,
            'L' => o.longest = true,
            'P' => o.syntax = .posix,
            'F' => o.literal = true,
            'u' => o.unicode_perl = true,
            'B' => o.bytes = true,
            else => return t.fail("unknown option {s}; see --help", .{a}),
        };
    }
    if (patterns.items.len == 0) {
        if (files.items.len == 0) {
            try t.err.writeAll(usage);
            try t.err.flush();
            return 2;
        }
        try patterns.append(arena, files.orderedRemove(0));
    }
    var culprit: ?usize = null;
    var re = regex.compileSet(t.gpa, patterns.items, o, &culprit) catch |e|
        return t.fail("{s}: {s}", .{ if (culprit) |c| patterns.items[c] else "patterns", regex.describe(e) });
    defer re.deinit();
    const spans = try arena.alloc(?regex.Span, @max(10, re.width / 2));

    var matches: u64 = 0;
    var status: u8 = 0;
    if (files.items.len == 0) try files.append(arena, "-");
    for (files.items) |name| {
        const stdin = std.mem.eql(u8, name, "-");
        const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(t.io, name, .{}) catch |e| {
            status = t.fail("{s}: {t}", .{ name, e });
            continue;
        };
        defer if (!stdin) file.close(t.io);
        const n = one(t, &re, file, mode, groups, with, spans) catch |e| switch (e) {
            error.WriteFailed => return e,
            error.BadReplacement => return t.fail("{s}: a backslash is followed by a digit or another", .{with}),
            else => {
                status = t.fail("{s}: {t}", .{ name, e });
                continue;
            },
        };
        matches += n;
        if (mode == .quiet and matches > 0) return 0;
        if (mode == .count) try t.out.print("{d}\n", .{n});
    }
    if (status != 0) return status;
    return @intFromBool(matches == 0);
}

fn one(t: Tool, re: *const regex.Regex, file: Io.File, mode: Mode, groups: bool, with: []const u8, spans: []?regex.Span) !u64 {
    var buffer: [1 << 16]u8 = undefined;
    var reader = file.readerStreaming(t.io, &.{});
    var n: u64 = 0;
    if (mode != .text and mode != .replace) {
        var st: regex.Stream = try .init(t.gpa, re, .{ .groups = groups });
        defer st.deinit();
        while (true) {
            while (try st.next(spans)) |_| {
                n += 1;
                if (mode == .quiet) return n;
                if (mode == .places) try printMatch(t.out, null, spans[0..if (groups) re.width / 2 else 1]);
            }
            if (st.ended) return n;
            const got = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
            if (got == 0) st.finish() else try st.push(buffer[0..got]);
        }
    }
    const text = reader.interface.allocRemaining(t.gpa, .unlimited) catch |e| return if (e == error.ReadFailed) reader.err.? else e;
    defer t.gpa.free(text);
    var s: regex.Scratch = try .init(t.gpa, re);
    defer s.deinit();
    if (mode == .replace) {
        try re.replaceAll(&s, text, with, t.out);
        return @intFromBool(re.isMatch(&s, text));
    }
    var it = re.iterator(&s, text);
    while (it.nextCaptures(spans)) |m| {
        n += 1;
        try printMatch(t.out, text, spans[0..if (groups) re.groupCount(m.pattern) else 1]);
    }
    return n;
}

fn printMatch(out: *Io.Writer, text: ?[]const u8, spans: []const ?regex.Span) !void {
    for (spans, 0..) |span, i| {
        if (i > 0) try out.writeByte('\t');
        const s = span orelse {
            if (text == null) try out.writeByte('-');
            continue;
        };
        if (text) |x| try out.writeAll(x[s.start..s.end]) else try out.print("{d}-{d}", .{ s.start, s.end });
    }
    try out.writeByte('\n');
}
