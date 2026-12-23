//! zfold - break long lines, as GNU fold does.

const std = @import("std");
const core = @import("core");
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zfold [OPTION]... [FILE]...
    \\Wrap input lines in each FILE, writing to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -b, --bytes         count bytes rather than columns
    \\  -c, --characters    count characters rather than columns
    \\  -s, --spaces        break at spaces
    \\  -w, --width=WIDTH   use WIDTH columns instead of 80
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\-WIDTH is an old form of -w WIDTH.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfold", help, run);
}

const O = enum { bytes, characters, spaces, width, digits, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'b', .l = "bytes" },
    .{ .id = .characters, .s = 'c', .l = "characters" },
    .{ .id = .spaces, .s = 's', .l = "spaces" },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digits, .s = c, .arg = .optional };
    break :digits d;
};

const Unit = enum { columns, characters, bytes };

var unit: Unit = .columns;
var width: u64 = 80;
var buf: [65536]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var spaces = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bytes => unit = .bytes,
        .characters => unit = .characters,
        .spaces => spaces = true,
        .width => width = parseWidth(o.value.?),
        .digits => {
            const a = args[p.i - 1];
            width = parseWidth(a[a.len - 1 - (if (o.value) |v| v.len else 0) ..]);
        },
        .help => core.help(),
        .version => core.version(),
    };
    var status: u8 = 0;
    for (text.files(p.operands.items)) |name| {
        const fd = text.open(name) orelse {
            status = 1;
            continue;
        };
        defer text.close(fd);
        var l: Line = .{ .hold = spaces };
        var have: usize = 0; // start of a character whose rest is still to be read
        while (true) {
            const n = text.read(fd, buf[have..]) catch |e| {
                core.fail(e, "{f}", .{core.qf(name)});
                status = 1;
                break;
            };
            const data = buf[0 .. have + n];
            if (n == 0) {
                l.put(data);
                break;
            }
            have = if (core.utf8) cut(data) else 0;
            l.put(data[0 .. data.len - have]);
            std.mem.copyForwards(u8, buf[0..have], data[data.len - have ..]);
        }
        core.out.write(l.held.items);
        if (core.out.failed()) break;
    }
    return status;
}

/// How many bytes at the end of `s` begin a character that is not complete.
fn cut(s: []const u8) usize {
    for (1..@min(4, s.len + 1)) |n| {
        const c = s[s.len - n];
        if (c < 0x80) return 0;
        if (c >= 0xc0) return if (text.unfinished(s[s.len - n ..])) n else 0;
    }
    return 0;
}

fn parseWidth(s: []const u8) u64 {
    const v = text.number(s);
    if (v == .value and v.value > 0 and v.value < std.math.maxInt(u64) - 9) return v.value;
    if (v == .invalid) core.die(1, "invalid number of columns: {f}", .{core.q(s)});
    core.dieErr(1, error.ERANGE, "invalid number of columns: {f}", .{core.q(s)});
}

const Line = struct {
    column: u64 = 0,
    /// Columns of the last character.
    wide: u64 = 1,
    /// The output line has something on it.
    begun: bool = false,
    /// Keep the output line in `held` until it is known where to break it.
    hold: bool,
    held: std.ArrayListUnmanaged(u8) = .empty,

    const Step = struct { len: usize = 1, column: u64, wide: u64 };

    /// The first character of `s`, the column after it, and the width that a
    /// backspace after it takes back.
    fn step(l: *const Line, s: []const u8) Step {
        if (unit != .bytes) switch (s[0]) {
            0x08 => return .{ .column = l.column -| l.wide, .wide = l.wide },
            '\r' => return .{ .column = 0, .wide = l.wide },
            '\t' => return .{ .column = l.column + 8 - l.column % 8, .wide = l.wide },
            else => {},
        };
        if (s[0] >= 0x80 and core.utf8) if (text.decode(s)) |c| {
            const wide: u64 = switch (unit) {
                .columns => text.width.of(c.cp),
                .characters => 1,
                .bytes => c.len,
            };
            return .{ .len = c.len, .column = l.column + wide, .wide = wide };
        };
        return .{ .column = l.column + 1, .wide = 1 };
    }

    fn out(l: *Line, s: []const u8) void {
        if (l.hold) l.held.appendSlice(core.arena, s) catch core.oom() else core.out.write(s);
        l.begun = true;
    }

    fn end(l: *Line) void {
        if (l.hold) {
            core.out.write(l.held.items);
            l.held.clearRetainingCapacity();
        }
        core.out.byte('\n');
        l.column = 0;
        l.begun = false;
    }

    fn put(l: *Line, data: []const u8) void {
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            if (c == '\n') {
                l.end();
                i += 1;
                continue;
            }
            // Text without control characters is taken as far as the line has room.
            if (plain(c) and l.column < width) {
                const most = data[i..][0..@intCast(@min(width - l.column, data.len - i))];
                var n: usize = 1;
                while (n < most.len and plain(most[n])) n += 1;
                l.out(most[0..n]);
                l.column += n;
                l.wide = 1;
                i += n;
                continue;
            }
            const next = l.step(data[i..]);
            if (next.column > width and l.begun) {
                if (!l.hold or !l.breakAtBlank()) l.end();
                continue;
            }
            // A character too wide for any line still goes on one.
            l.out(data[i..][0..next.len]);
            l.column = next.column;
            l.wide = next.wide;
            i += next.len;
        }
    }

    /// Print up to the last blank and keep the rest as the start of the next line.
    fn breakAtBlank(l: *Line) bool {
        const n = afterBlank(l.held.items);
        if (n == 0) return false;
        core.out.write(l.held.items[0..n]);
        core.out.byte('\n');
        const left = l.held.items.len - n;
        std.mem.copyForwards(u8, l.held.items[0..left], l.held.items[n..]);
        l.held.shrinkRetainingCapacity(left);
        l.column = 0;
        var i: usize = 0;
        while (i < left) {
            const next = l.step(l.held.items[i..]);
            l.column = next.column;
            l.wide = next.wide;
            i += next.len;
        }
        l.begun = left > 0;
        return true;
    }
};

/// Whether this byte is a character that takes one column.
inline fn plain(c: u8) bool {
    return c >= ' ' and (c < 0x80 or !core.utf8);
}

/// The index just after the last blank in `s`, or 0.
fn afterBlank(s: []const u8) usize {
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == ' ' or s[i] == '\t') return i + 1;
        if (s[i] >= 0xc0 and core.utf8) {
            const n = text.blankLen(s[i..]);
            if (n > 0) return i + n;
        }
    }
    return 0;
}
