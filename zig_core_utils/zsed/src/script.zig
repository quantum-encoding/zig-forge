//! Reads sed scripts into commands.

const std = @import("std");
const core = @import("core");
const regex = core.regex;

pub const Re = struct {
    /// Null for "//", which stands for the last expression used.
    r: ?regex.Regex,
    src: []const u8,
    icase: bool = false,
    multi: bool = false,
};

pub const Addr = union(enum) {
    line: u64,
    /// FIRST~STEP
    step: struct { first: u64, step: u64 },
    last,
    re: *Re,
    /// +N and ~N, as second address only.
    plus: u64,
    multiple: u64,
};

pub const Case = enum { keep, upper, lower };
pub const Part = union(enum) {
    text: []const u8,
    group: u8,
    /// \U, \L and \E: until further notice.
    mode: Case,
    /// \u and \l: the next character only.
    once: Case,
};

pub const State = enum { inactive, active, closed };

/// Where w, W and s///w write.
pub const File = struct {
    name: []const u8,
    out: *core.Out,
    /// The last line written had no newline; the next one needs it first.
    missing: bool = false,
};

pub const Command = struct {
    a1: ?Addr = null,
    a2: ?Addr = null,
    neg: bool = false,
    c: u8,
    state: State = .inactive,
    /// Last line of an active range that ends at a line number.
    end: u64 = 0,
    /// Text of a, i, c; name for r, R; command for e; label for b, t, T and ":".
    text: ?[]const u8 = null,
    /// Where b, t, T go, and "{" when not selected.
    jump: usize = 0,
    /// Argument of l, q, Q.
    int: ?u64 = null,
    file: ?*File = null,
    // s
    re: *Re = undefined,
    parts: []const Part = &.{},
    source: []const u8 = "",
    max_group: u8 = 0,
    nth: u64 = 0,
    global: bool = false,
    print: u8 = 0,
    eval: bool = false,
    // y
    map: ?*const [256]u8 = null,
    from: []const u8 = "",
    to: []const u8 = "",
};

pub const Chunk = struct { text: []const u8, file: ?[]const u8 = null };

pub var extended = false;
pub var posix = false;
pub var sandbox = false;
pub var zero = false;
/// Set when the script begins with "#n".
pub var quiet = false;

var files: std.ArrayListUnmanaged(*File) = .empty;

pub fn openFiles() []const *File {
    return files.items;
}

const Parser = struct {
    s: []const u8 = "",
    i: usize = 0,
    /// Offsets in `s` at which each -e argument starts; empty for a file.
    starts: []const usize = &.{},
    first_e: usize = 1,
    file: ?[]const u8 = null,
    cmds: std.ArrayListUnmanaged(Command) = .empty,
    blocks: std.ArrayListUnmanaged(struct { at: usize, expr: usize }) = .empty,

    fn bad(p: *Parser, comptime fmt: []const u8, args: anytype) noreturn {
        if (p.file) |f| {
            const line = 1 + std.mem.count(u8, p.s[0..@min(p.i, p.s.len)], "\n");
            core.die(1, "file {s} line {d}: " ++ fmt, .{ f, line } ++ args);
        }
        var n: usize = 0;
        while (n + 1 < p.starts.len and p.starts[n + 1] <= p.i) n += 1;
        core.die(1, "-e expression #{d}, char {d}: " ++ fmt, .{ p.first_e + n, p.i - p.starts[n] } ++ args);
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn blanks(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == '\n' or !std.ascii.isWhitespace(c)) return;
            p.i += 1;
        }
    }

    fn number(p: *Parser) ?u64 {
        const b = p.i;
        var v: u64 = 0;
        while (p.peek()) |c| : (p.i += 1) {
            if (!std.ascii.isDigit(c)) break;
            v = v *| 10 +| (c - '0');
        }
        return if (p.i > b) v else null;
    }

    /// Text up to an unescaped `d`. An escaped `d` loses its backslash, except "&"
    /// outside a pattern, where that would change the meaning. Null when `d` is missing.
    fn delimited(p: *Parser, d: u8, pattern: bool) ?[]const u8 {
        var b: std.ArrayListUnmanaged(u8) = .empty;
        while (p.peek()) |c| {
            if (c == '\n') return null;
            if (pattern and c == '[' and d != '[') {
                p.bracket(&b) orelse return null;
                continue;
            }
            p.i += 1;
            if (c == d) return b.items;
            if (c == '\\') {
                const n = p.peek() orelse return null;
                p.i += 1;
                if (n == 'n' and pattern and n != d) {
                    put(&b, "\n");
                } else {
                    if (n != '\n' and (n != d or (!pattern and n == '&'))) put(&b, "\\");
                    put(&b, &.{n});
                }
            } else put(&b, &.{c});
        }
        return null;
    }

    /// Copy a bracket expression, in which the delimiter is an ordinary character.
    fn bracket(p: *Parser, b: *std.ArrayListUnmanaged(u8)) ?void {
        const s = p.s;
        var i = p.i + 1;
        if (i < s.len and s[i] == '^') i += 1;
        if (i < s.len and s[i] == ']') i += 1;
        while (true) : (i += 1) {
            if (i >= s.len or s[i] == '\n') {
                p.i = i;
                return null;
            }
            if (s[i] == ']') break;
            if (s[i] == '[' and i + 1 < s.len and std.mem.indexOfScalar(u8, ":.=", s[i + 1]) != null) {
                // "[:", "[." and "[=" run to the same character and "]".
                const e = std.mem.indexOfPos(u8, s, i + 2, &.{ s[i + 1], ']' }) orelse continue;
                i = e + 1;
            }
        }
        put(b, s[p.i .. i + 1]);
        p.i = i + 1;
    }

    /// The character an escape such as \t or \x41 at `s[i]` (past the backslash)
    /// stands for, and how long it is. Null when it is none of those.
    fn special(p: *Parser, s: []const u8, i: usize) ?struct { c: u8, len: usize } {
        const simple: u8 = switch (s[i]) {
            'a' => 7,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            'c' => {
                if (i + 1 >= s.len) return null;
                const x = s[i + 1];
                if (x != '\\') return .{ .c = std.ascii.toUpper(x) ^ 0x40, .len = 2 };
                if (i + 2 >= s.len or s[i + 2] != '\\') p.bad("recursive escaping after \\c not allowed", .{});
                return .{ .c = '\\' ^ 0x40, .len = 3 };
            },
            'd', 'o', 'x' => {
                const base: u8, const most: usize = switch (s[i]) {
                    'd' => .{ 10, 3 },
                    'o' => .{ 8, 3 },
                    else => .{ 16, 2 },
                };
                var v: u32 = 0;
                var n: usize = 0;
                while (n < most and i + 1 + n < s.len) : (n += 1) v = v * base + (std.fmt.charToDigit(s[i + 1 + n], base) catch break);
                if (n == 0) return null;
                return .{ .c = @truncate(v), .len = n + 1 };
            },
            else => return null,
        };
        return .{ .c = simple, .len = 1 };
    }

    fn compile(p: *Parser, raw: []const u8, icase: bool, multi: bool) *Re {
        const re = core.arena.create(Re) catch core.oom();
        re.* = .{ .r = null, .src = raw, .icase = icase, .multi = multi };
        if (raw.len == 0) {
            if (icase or multi) p.bad("cannot specify modifiers on empty regexp", .{});
            return re;
        }
        var b: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                if (p.special(raw, i + 1)) |x| {
                    put(&b, &.{x.c});
                    i += 1 + x.len;
                } else {
                    // \+ \? and \| are GNU's additions to basic syntax.
                    const plain = posix and !extended and std.mem.indexOfScalar(u8, "+?|", raw[i + 1]) != null;
                    put(&b, raw[i..][@intFromBool(plain)..2]);
                    i += 2;
                }
            } else {
                put(&b, raw[i..][0..1]);
                i += 1;
            }
        }
        re.r = regex.Regex.compile(core.arena, b.items, .{
            .syntax = if (extended) .extended else .basic,
            .strict = true,
            .icase = icase,
            .newline = multi,
            .eol = if (zero) 0 else '\n',
            .utf8 = core.utf8,
        }) catch |e| p.bad("{s}", .{regex.message(e)});
        return re;
    }

    fn address(p: *Parser) ?Addr {
        const c = p.peek() orelse return null;
        switch (c) {
            '0'...'9' => {
                const n = p.number().?;
                const save = p.i;
                p.blanks();
                if (p.peek() == '~') {
                    p.i += 1;
                    p.blanks();
                    const step = p.number() orelse 0;
                    return if (step == 0) .{ .line = n } else .{ .step = .{ .first = n, .step = step } };
                }
                p.i = save;
                return .{ .line = n };
            },
            '+', '~' => {
                p.i += 1;
                p.blanks();
                const n = p.number() orelse 0;
                return if (c == '+') .{ .plus = n } else .{ .multiple = n };
            },
            '$' => {
                p.i += 1;
                return .last;
            },
            '/', '\\' => {
                p.i += 1;
                var d = c;
                if (c == '\\') {
                    d = p.peek() orelse p.bad("unterminated address regex", .{});
                    p.i += 1;
                }
                const s = p.delimited(d, true) orelse p.bad("unterminated address regex", .{});
                var icase = false;
                var multi = false;
                while (true) {
                    p.blanks();
                    switch (p.peek() orelse 0) {
                        'I' => icase = true,
                        'M' => multi = true,
                        else => break,
                    }
                    p.i += 1;
                }
                return .{ .re = p.compile(s, icase, multi) };
            },
            else => return null,
        }
    }

    fn endOfCommand(p: *Parser) void {
        p.blanks();
        const c = p.peek() orelse return;
        if (c == '}' or c == '#') return;
        p.i += 1;
        if (c != '\n' and c != ';') p.bad("extra characters after command", .{});
    }

    /// A label, up to white space or a semicolon.
    fn label(p: *Parser, brace_ends: bool) []const u8 {
        p.blanks();
        const b = p.i;
        while (p.peek()) |c| : (p.i += 1) {
            if (std.ascii.isWhitespace(c) or c == ';' or (brace_ends and c == '}')) break;
        }
        return core.dupe(p.s[b..p.i]);
    }

    fn restOfLine(p: *Parser) []const u8 {
        p.blanks();
        const e = std.mem.indexOfScalarPos(u8, p.s, p.i, '\n') orelse p.s.len;
        defer p.i = @min(e + 1, p.s.len);
        return p.s[p.i..e];
    }

    fn fileName(p: *Parser) []const u8 {
        p.blanks();
        if (p.peek() == null or p.peek() == '\n') p.bad("missing filename in r/R/w/W commands", .{});
        return p.restOfLine();
    }

    fn noSandbox(p: *Parser) void {
        if (sandbox) p.bad("e/r/w commands disabled in sandbox mode", .{});
    }

    /// The text of a, i and c: up to a newline that has no backslash before it.
    fn textArgument(p: *Parser) ?[]const u8 {
        p.blanks();
        const c = p.peek() orelse p.bad("expected \\ after `a', `c' or `i'", .{});
        if (posix and c != '\\') p.i += 1;
        if (c == '\n' or (posix and c != '\\')) p.bad("expected \\ after `a', `c' or `i'", .{});
        if (c == '\\') {
            p.i += 1;
            const save = p.i;
            p.blanks();
            const n = p.peek() orelse return null;
            if (n == '\n') p.i += 1 else p.i = save;
        }
        var b: std.ArrayListUnmanaged(u8) = .empty;
        while (p.peek()) |x| {
            p.i += 1;
            if (x == '\n') break;
            if (x != '\\') {
                put(&b, &.{x});
                continue;
            }
            const n = p.peek() orelse break;
            if (p.special(p.s, p.i)) |e| {
                put(&b, &.{e.c});
                p.i += e.len;
            } else {
                put(&b, &.{n});
                p.i += 1;
            }
        }
        put(&b, "\n");
        return b.items;
    }

    fn replacement(p: *Parser, s: []const u8, cmd: *Command) void {
        var parts: std.ArrayListUnmanaged(Part) = .empty;
        var b: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            var part: ?Part = null;
            if (s[i] == '&') {
                part = .{ .group = 0 };
                i += 1;
            } else if (s[i] == '\\' and i + 1 < s.len) {
                const c = s[i + 1];
                part = switch (c) {
                    '0'...'9' => .{ .group = c - '0' },
                    'U', 'L', 'E', 'u', 'l' => if (posix) null else switch (c) {
                        'U' => .{ .mode = .upper },
                        'L' => .{ .mode = .lower },
                        'E' => .{ .mode = .keep },
                        'u' => .{ .once = .upper },
                        else => .{ .once = .lower },
                    },
                    else => null,
                };
                if (part != null) {
                    i += 2;
                } else if (p.special(s, i + 1)) |x| {
                    put(&b, &.{x.c});
                    i += 1 + x.len;
                } else {
                    // "\c" with nothing after it is a backslash.
                    put(&b, &.{if (c == 'c') '\\' else c});
                    i += 2;
                }
            } else {
                put(&b, &.{s[i]});
                i += 1;
            }
            if (part) |x| {
                if (b.items.len > 0) add(&parts, .{ .text = core.dupe(b.items) });
                b.clearRetainingCapacity();
                add(&parts, x);
                if (x == .group) cmd.max_group = @max(cmd.max_group, x.group);
            }
        }
        if (b.items.len > 0) add(&parts, .{ .text = b.items });
        cmd.parts = parts.items;
        cmd.source = s;
    }

    fn substitute(p: *Parser, cmd: *Command) void {
        const d = p.peek() orelse p.bad("unterminated `s' command", .{});
        if (d == '\n' or d == '\\') p.bad("unterminated `s' command", .{});
        p.i += 1;
        const pat = p.delimited(d, true) orelse p.bad("unterminated `s' command", .{});
        const rep = p.delimited(d, false) orelse p.bad("unterminated `s' command", .{});
        var icase = false;
        var multi = false;
        while (true) {
            const c = p.peek() orelse break;
            if (c == '}' or c == '#') break;
            p.i += 1;
            if (posix and std.mem.indexOfScalar(u8, "iImMe", c) != null) p.bad("unknown option to `s'", .{});
            switch (c) {
                '\n', ';' => break,
                ' ', '\t', '\r' => {},
                'i', 'I' => icase = true,
                'm', 'M' => multi = true,
                'e' => {
                    p.noSandbox();
                    cmd.eval = true;
                },
                'p' => {
                    if (cmd.print > 0) p.bad("multiple `p' options to `s' command", .{});
                    // With "e" after it, the text is shown before it is run as well.
                    cmd.print = 1;
                },
                'g' => {
                    if (cmd.global) p.bad("multiple `g' options to `s' command", .{});
                    cmd.global = true;
                },
                '0'...'9' => {
                    p.i -= 1;
                    const n = p.number().?;
                    if (cmd.nth != 0) p.bad("multiple number options to `s' command", .{});
                    if (n == 0) p.bad("number option to `s' command may not be zero", .{});
                    cmd.nth = n;
                },
                'w' => {
                    p.noSandbox();
                    cmd.file = p.outputFile(p.fileName());
                    break;
                },
                else => p.bad("unknown option to `s'", .{}),
            }
        }
        cmd.re = p.compile(pat, icase, multi);
        p.replacement(rep, cmd);
        if (cmd.re.r) |r| if (cmd.max_group > r.groups)
            p.bad("invalid reference \\{d} on `s' command's RHS", .{cmd.max_group});
    }

    /// The characters of one side of y.
    fn letters(p: *Parser, s: []const u8) []const u8 {
        var b: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] != '\\' or i + 1 >= s.len) {
                put(&b, &.{s[i]});
                i += 1;
            } else if (p.special(s, i + 1)) |x| {
                put(&b, &.{x.c});
                i += 1 + x.len;
            } else {
                put(&b, &.{s[i + 1]});
                i += 2;
            }
        }
        return b.items;
    }

    fn transliterate(p: *Parser, cmd: *Command) void {
        const d = p.peek() orelse p.bad("unterminated `y' command", .{});
        if (d == '\n' or d == '\\') p.bad("unterminated `y' command", .{});
        p.i += 1;
        const a = p.letters(p.delimited(d, false) orelse p.bad("unterminated `y' command", .{}));
        const b = p.letters(p.delimited(d, false) orelse p.bad("unterminated `y' command", .{}));
        cmd.from = a;
        cmd.to = b;
        var i: usize = 0;
        var j: usize = 0;
        var wide = false;
        while (i < a.len and j < b.len) {
            const x = regex.decode(a, i, core.utf8).len;
            const y = regex.decode(b, j, core.utf8).len;
            if (x > 1 or y > 1) wide = true;
            i += x;
            j += y;
        }
        if (i < a.len or j < b.len) p.bad("strings for `y' command are different lengths", .{});
        if (!wide) {
            const map = core.arena.create([256]u8) catch core.oom();
            for (map, 0..) |*m, c| m.* = @intCast(c);
            // The first of two equal letters counts.
            var k = a.len;
            while (k > 0) {
                k -= 1;
                map[a[k]] = b[k];
            }
            cmd.map = map;
        }
        p.endOfCommand();
    }

    fn outputFile(p: *Parser, n: []const u8) *File {
        _ = p;
        for (files.items) |f| if (std.mem.eql(u8, f.name, n)) return f;
        const f = core.arena.create(File) catch core.oom();
        f.* = .{ .name = core.dupe(n), .out = undefined };
        if (std.mem.eql(u8, n, "/dev/stdout")) {
            f.out = core.out;
        } else {
            f.out = core.arena.create(core.Out) catch core.oom();
            const fd = if (std.mem.eql(u8, n, "/dev/stderr")) 2 else core.sys.open(n, .{ .mode = .w, .create = true, .trunc = true }) catch |e|
                core.dieErr(4, e, "couldn't open file {s}", .{n});
            f.out.* = .init(fd, core.alloc(u8, 4096));
            f.out.line_buffered = fd == 2;
        }
        files.append(core.arena, f) catch core.oom();
        return f;
    }

    fn run(p: *Parser) void {
        while (true) {
            while (p.peek()) |c| {
                if (c != ';' and !std.ascii.isWhitespace(c)) break;
                p.i += 1;
            }
            const first = p.peek() orelse return;
            if (first == '#') {
                _ = p.restOfLine();
                continue;
            }
            var cmd: Command = .{ .c = 0 };
            cmd.a1 = p.address();
            if (cmd.a1) |a| {
                if (a == .plus or a == .multiple) p.bad("invalid usage of +N or ~N as first address", .{});
                p.blanks();
                if (p.peek() == ',') {
                    p.i += 1;
                    p.blanks();
                    cmd.a2 = p.address() orelse {
                        if (p.peek() != null) p.i += 1;
                        p.bad("unexpected `,'", .{});
                    };
                }
            }
            p.blanks();
            var c = p.peek() orelse p.bad("missing command", .{});
            p.i += 1;
            const zero_line = if (cmd.a1) |a| (a == .line and a.line == 0) else false;
            if (zero_line and (posix or cmd.a2 == null or cmd.a2.? != .re)) p.bad("invalid usage of line address 0", .{});
            if (zero_line) cmd.state = .active;
            if (c == '!') {
                cmd.neg = true;
                p.blanks();
                c = p.peek() orelse p.bad("missing command", .{});
                p.i += 1;
                if (c == '!') p.bad("multiple `!'s", .{});
            }
            if (c == '\n') {
                p.i -= 1;
                p.bad("missing command", .{});
            }
            cmd.c = c;
            p.command(&cmd);
            if (c != 'v') p.cmds.append(core.arena, cmd) catch core.oom();
        }
    }

    fn command(p: *Parser, cmd: *Command) void {
        switch (cmd.c) {
            '{' => p.blocks.append(core.arena, .{ .at = p.cmds.items.len, .expr = 0 }) catch core.oom(),
            '}' => {
                const open = p.blocks.pop() orelse p.bad("unexpected `}}'", .{});
                if (cmd.a1 != null) p.bad("}} doesn't want any addresses", .{});
                p.cmds.items[open.at].jump = p.cmds.items.len;
                p.endOfCommand();
            },
            ':' => {
                if (cmd.a1 != null) p.bad(": doesn't want any addresses", .{});
                const l = p.label(false);
                if (l.len == 0) p.bad("\":\" lacks a label", .{});
                cmd.text = l;
            },
            '=', 'd', 'D', 'F', 'g', 'G', 'h', 'H', 'n', 'N', 'p', 'P', 'z', 'x' => p.endOfCommand(),
            'a', 'i', 'c' => cmd.text = p.textArgument(),
            'b', 't', 'T' => {
                cmd.text = p.label(true);
                p.endOfCommand();
            },
            'e' => {
                p.noSandbox();
                cmd.text = p.restOfLine();
            },
            'l', 'q', 'Q' => {
                if (cmd.c != 'l' and cmd.a2 != null) p.bad("command only uses one address", .{});
                p.blanks();
                cmd.int = p.number();
                p.endOfCommand();
            },
            'r', 'R' => {
                p.noSandbox();
                cmd.text = p.fileName();
            },
            'w', 'W' => {
                p.noSandbox();
                cmd.file = p.outputFile(p.fileName());
            },
            's' => p.substitute(cmd),
            'y' => p.transliterate(cmd),
            'v' => {
                const want = p.label(true);
                if (core.vercmp.order(want, "4.9") == .gt) p.bad("expected newer version of sed", .{});
                p.endOfCommand();
            },
            else => |c| p.bad("unknown command: `{s}'", .{&[_]u8{c}}),
        }
    }
};

fn put(b: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    b.appendSlice(core.arena, s) catch core.oom();
}
fn add(l: *std.ArrayListUnmanaged(Part), x: Part) void {
    l.append(core.arena, x) catch core.oom();
}

/// Compile the script; an error ends the program with GNU's message.
pub fn parse(chunks: []const Chunk) []Command {
    var p: Parser = .{};
    quiet = chunks.len > 0 and std.mem.startsWith(u8, chunks[0].text, "#n");
    var k: usize = 0;
    var expr: usize = 1;
    while (k < chunks.len) {
        p.i = 0;
        p.file = chunks[k].file;
        if (p.file != null) {
            p.s = chunks[k].text;
            k += 1;
        } else {
            // Neighbouring -e arguments are lines of one text, so that "a\" can
            // take its text from the next one.
            var b: std.ArrayListUnmanaged(u8) = .empty;
            var starts: std.ArrayListUnmanaged(usize) = .empty;
            p.first_e = expr;
            while (k < chunks.len and chunks[k].file == null) : (k += 1) {
                if (starts.items.len > 0) put(&b, "\n");
                starts.append(core.arena, b.items.len) catch core.oom();
                put(&b, chunks[k].text);
                expr += 1;
            }
            p.s = b.items;
            p.starts = starts.items;
        }
        p.run();
    }
    if (p.blocks.items.len > 0) {
        p.i = if (p.file == null) p.starts[p.starts.len - 1] else p.i;
        p.bad("unmatched `{{'", .{});
    }
    const cmds = p.cmds.items;
    for (cmds) |*c| {
        if (c.c != 'b' and c.c != 't' and c.c != 'T') continue;
        c.jump = cmds.len;
        const l = c.text.?;
        if (l.len == 0) continue;
        for (cmds, 0..) |*x, i| if (x.c == ':' and std.mem.eql(u8, x.text.?, l)) {
            c.jump = i;
        };
        if (c.jump == cmds.len) core.die(4, "can't find label for jump to `{s}'", .{l});
    }
    return cmds;
}
