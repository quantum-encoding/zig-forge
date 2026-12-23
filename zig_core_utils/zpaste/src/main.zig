//! zpaste - join lines of files side by side, as GNU paste does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zpaste [OPTION]... [FILE]...
    \\Write lines consisting of the sequentially corresponding lines from each FILE,
    \\separated by TABs, to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -d, --delimiters=LIST    reuse characters from LIST instead of TABs;
    \\                             \0 stands for no delimiter, and \b \f \n \r \t
    \\                             \v \\ are understood
    \\  -s, --serial             paste one file at a time instead of in parallel
    \\  -z, --zero-terminated    lines end with NUL, not newline
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpaste", help, run);
}

const O = enum { delimiters, serial, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .delimiters, .s = 'd', .l = "delimiters", .arg = .required },
    .{ .id = .serial, .s = 's', .l = "serial" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// What goes between columns, taken in turn; an entry may be empty.
var delims: []const []const u8 = &.{"\t"};
var eol: u8 = '\n';

fn run(args: []const []const u8) u8 {
    var in_turn = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .delimiters => delims = parseDelims(o.value.?),
        .serial => in_turn = true,
        .zero => eol = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const names = text.files(p.operands.items);
    return if (in_turn) serial(names) else parallel(names);
}

fn parseDelims(v: []const u8) []const []const u8 {
    if (v.len == 0) return &.{""};
    var o: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < v.len) {
        var d = v[i..][0..text.charLen(v[i..])];
        i += d.len;
        if (d[0] == '\\') {
            if (i == v.len) core.die(1, "delimiter list ends with an unescaped backslash: {s}", .{v});
            d = switch (v[i]) {
                '0' => "",
                'b' => "\x08",
                'f' => "\x0c",
                'n' => "\n",
                'r' => "\r",
                't' => "\t",
                'v' => "\x0b",
                else => v[i..][0..text.charLen(v[i..])],
            };
            i += text.charLen(v[i..]);
        }
        o.append(core.arena, d) catch core.oom();
    }
    return o.items;
}

const Column = struct { name: []const u8, lines: ?*core.input.Lines };

fn parallel(names: []const []const u8) u8 {
    const out = core.out;
    const columns = core.alloc(Column, names.len);
    // All uses of "-" take lines from the same stream in turn.
    var shared: ?*core.input.Lines = null;
    for (names, columns) |name, *c| {
        const std_in = std.mem.eql(u8, name, "-");
        if (std_in and shared != null) {
            c.* = .{ .name = name, .lines = shared };
            continue;
        }
        const fd = if (std_in) 0 else sys.open(name, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
        const l = &core.alloc(core.input.Lines, 1)[0];
        l.* = .init(fd, eol);
        c.* = .{ .name = name, .lines = l };
        if (std_in) shared = l;
    }
    var status: u8 = 0;
    var open = columns.len;
    while (open > 0 and !out.failed()) {
        var any = false; // this row has a line from some file
        var skipped: usize = 0; // columns before it that have none
        for (columns, 0..) |*c, i| {
            const line = if (c.lines) |l| l.next() catch |e| blk: {
                core.fail(e, "{f}", .{core.qf(c.name)});
                status = 1;
                break :blk null;
            } else null;
            if (line) |l| {
                if (!any) for (0..skipped) |k| out.write(delims[k % delims.len]);
                any = true;
                out.write(l.text);
            } else if (c.lines) |l| {
                if (l.fd != 0) sys.close(l.fd);
                c.lines = null;
                open -= 1;
            }
            if (i + 1 < columns.len) {
                if (any) out.write(delims[i % delims.len]) else skipped += 1;
            }
        }
        if (any) out.byte(eol);
    }
    return status;
}

fn serial(names: []const []const u8) u8 {
    const out = core.out;
    var status: u8 = 0;
    const buf = core.alloc(u8, 131072);
    for (names) |name| {
        const fd = text.open(name) orelse {
            status = 1;
            continue;
        };
        defer text.close(fd);
        // A line end becomes a delimiter once it is known that more follows.
        var held = false;
        var turn: usize = 0;
        while (true) {
            const n = text.read(fd, buf) catch |e| {
                core.fail(e, "{f}", .{core.qf(name)});
                status = 1;
                break;
            };
            if (n == 0) break;
            var rest: []const u8 = buf[0..n];
            while (rest.len > 0) {
                if (held) {
                    out.write(delims[turn]);
                    turn = if (turn + 1 == delims.len) 0 else turn + 1;
                    held = false;
                }
                const nl = std.mem.indexOfScalar(u8, rest, eol);
                const len = nl orelse rest.len;
                out.write(rest[0..len]);
                held = nl != null;
                rest = rest[len + @intFromBool(held) ..];
            }
        }
        out.byte(eol);
        if (out.failed()) break;
    }
    return status;
}
