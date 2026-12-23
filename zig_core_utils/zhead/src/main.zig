//! zhead - print the first part of files, as GNU head does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zhead [OPTION]... [FILE]...
    \\Print the first 10 lines of each FILE to standard output.
    \\With more than one FILE, precede each with a header giving the file name.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -c, --bytes=[-]NUM       print the first NUM bytes of each file;
    \\                             with '-', print all but the last NUM bytes
    \\  -n, --lines=[-]NUM       print the first NUM lines instead of the first 10;
    \\                             with '-', print all but the last NUM lines
    \\  -q, --quiet, --silent    never print headers giving file names
    \\  -v, --verbose            always print headers giving file names
    \\  -z, --zero-terminated    lines end with NUL, not newline
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\NUM may have a multiplier suffix: b 512, kB 1000, K 1024, MB 1000*1000,
    \\M 1024*1024, and so on for G, T, P, E, Z, Y, R, Q. KiB=K, MiB=M, and so on.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zhead", help, run);
}

const O = enum { bytes, lines, quiet, verbose, zero, digit, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'c', .l = "bytes", .arg = .required },
    .{ .id = .lines, .s = 'n', .l = "lines", .arg = .required },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digit, .s = c };
    break :digits d;
};

const Headers = enum { several, always, never };

const What = struct {
    unit: enum { lines, bytes } = .lines,
    n: u64 = 10,
    /// Print all but the last `n`.
    but: bool = false,

    fn set(w: *What, v: []const u8, in_bytes: bool) void {
        w.but = v.len > 0 and v[0] == '-';
        const s = if (w.but) v[1..] else v;
        w.unit = if (in_bytes) .bytes else .lines;
        w.n = if (in_bytes) text.amount(s, "bytes") else text.amount(s, "lines");
    }
};

var delim: u8 = '\n';
var headers: Headers = .several;
var buf: [131072]u8 = undefined;

fn run(all: []const []const u8) u8 {
    var what: What = .{};
    var args = all;
    if (args.len > 0 and args[0].len > 1 and args[0][0] == '-' and std.ascii.isDigit(args[0][1])) {
        oldForm(&what, args[0][1..]);
        args = args[1..];
    }
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bytes => what.set(o.value.?, true),
        .lines => what.set(o.value.?, false),
        .quiet => headers = .never,
        .verbose => headers = .always,
        .zero => delim = 0,
        .digit => {
            // A bare count is understood only as the first argument.
            const a = args[p.i - 1];
            core.usageErr(1, "invalid trailing option -- {c}", .{a[a.len - p.cluster.len - 1]});
        },
        .help => core.help(),
        .version => core.version(),
    };
    const names = text.files(p.operands.items);
    const show = headers == .always or (headers == .several and names.len > 1);
    var status: u8 = 0;
    var shown = false;
    for (names) |name| {
        const std_in = std.mem.eql(u8, name, "-");
        const title = if (std_in) "standard input" else name;
        const fd = if (std_in) 0 else sys.open(name, .{}) catch |e| {
            core.fail(e, "cannot open {f} for reading", .{core.qa(name)});
            status = 1;
            continue;
        };
        defer if (!std_in) sys.close(fd);
        if (show) {
            core.out.print("{s}==> ", .{if (shown) "\n" else ""});
            core.out.write(title);
            core.out.write(" <==\n");
            shown = true;
        }
        print(fd, what) catch |e| {
            core.fail(e, "error reading {f}", .{core.qa(title)});
            status = 1;
        };
        text.checkOut();
        if (core.out.failed()) break;
    }
    return status;
}

/// "-5", "-5c", "-2kqv": a count, then letters for the unit and for other options.
fn oldForm(what: *What, a: []const u8) void {
    const letters = std.mem.trimStart(u8, a, "0123456789");
    const digits = a[0 .. a.len - letters.len];
    var unit: []const u8 = "";
    for (letters) |c| switch (c) {
        'c' => {
            what.unit = .bytes;
            unit = "";
        },
        'b', 'k', 'm' => {
            what.unit = .bytes;
            unit = switch (c) {
                'b' => "b",
                'k' => "k",
                else => "m",
            };
        },
        'l' => what.unit = .lines,
        'q' => headers = .never,
        'v' => headers = .always,
        'z' => delim = 0,
        else => core.usageErr(1, "invalid trailing option -- {c}", .{c}),
    };
    what.set(std.mem.concat(core.arena, u8, &.{ digits, unit }) catch core.oom(), what.unit == .bytes);
}

fn print(fd: sys.fd_t, what: What) sys.Error!void {
    if (what.but) return if (what.unit == .bytes) butBytes(fd, what.n) else butLines(fd, what.n);
    return if (what.unit == .bytes) bytes(fd, what.n) else lines(fd, what.n);
}

/// Reads no more than it prints.
fn bytes(fd: sys.fd_t, n: u64) sys.Error!void {
    var left = n;
    while (left > 0) {
        const got = try text.read(fd, buf[0..@min(left, buf.len)]);
        if (got == 0) return;
        core.out.write(buf[0..got]);
        left -= got;
    }
}

fn lines(fd: sys.fd_t, n: u64) sys.Error!void {
    var left = n;
    while (left > 0) {
        const got = try text.read(fd, &buf);
        if (got == 0) return;
        const k = text.count(buf[0..got], delim);
        if (k < left) {
            core.out.write(buf[0..got]);
            left -= k;
            continue;
        }
        const end = text.afterNth(buf[0..got], delim, @intCast(left));
        core.out.write(buf[0..end]);
        // Leave the rest for whoever reads this file next.
        if (end < got) _ = sys.seek(fd, @as(i64, @intCast(end)) - @as(i64, @intCast(got)), .cur) catch 0;
        return;
    }
}

/// Input that something else may go on reading after the part printed here.
const Rest = struct {
    fd: sys.fd_t,
    at: ?u64 = null,
    size: u64 = 0,
    before: u64,

    fn init(fd: sys.fd_t) Rest {
        var r: Rest = .{ .fd = fd, .before = core.out.position() };
        const st = sys.fstat(fd) catch return r;
        if (!st.isReg()) return r;
        r.at = sys.seek(fd, 0, .cur) catch return r;
        r.size = @intCast(st.size);
        return r;
    }

    /// Move back to the end of what has been printed.
    fn leave(r: Rest) void {
        const at = r.at orelse return;
        _ = sys.seek(r.fd, @intCast(at + core.out.position() - r.before), .set) catch 0;
    }
};

fn butBytes(fd: sys.fd_t, n: u64) sys.Error!void {
    const rest: Rest = .init(fd);
    // A small size may be that of a file the kernel makes up while it is read.
    if (rest.at) |at| if (rest.size > 4096) return bytes(fd, rest.size -| at -| n);
    var t: text.Tail = .{};
    while (try t.fill(fd, null)) {
        while (t.bytes - t.first.?.n >= n) {
            const b = t.first.?;
            if (b == t.last) break;
            core.out.write(b.data[0..b.n]);
            t.drop();
        }
    }
    var left = t.bytes -| n;
    var p = t.first;
    while (p) |b| : (p = b.next) {
        const k: usize = @intCast(@min(left, b.n));
        core.out.write(b.data[0..k]);
        left -= k;
        if (left == 0) break;
    }
    rest.leave();
}

fn butLines(fd: sys.fd_t, n: u64) sys.Error!void {
    const rest: Rest = .init(fd);
    var t: text.Tail = .{};
    while (try t.fill(fd, delim)) {
        while (t.first != t.last and t.ends - t.first.?.ends > n) {
            const b = t.first.?;
            core.out.write(b.data[0..b.n]);
            t.drop();
        }
    }
    var left = (t.ends + @intFromBool(t.unended(delim))) -| n;
    var p = t.first;
    while (p) |b| : (p = b.next) {
        if (left == 0) break;
        const whole = b.ends < left;
        core.out.write(b.data[0..if (whole) b.n else text.afterNth(b.data[0..b.n], delim, @intCast(left))]);
        left -= @min(left, b.ends);
    }
    rest.leave();
}
