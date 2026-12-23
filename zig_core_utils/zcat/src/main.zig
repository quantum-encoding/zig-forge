//! zcat - concatenate files to standard output, as GNU cat does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zcat [OPTION]... [FILE]...
    \\Concatenate FILE(s) to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -A, --show-all           equivalent to -vET
    \\  -b, --number-nonblank    number nonempty output lines, overrides -n
    \\  -e                       equivalent to -vE
    \\  -E, --show-ends          display $ or ^M$ at end of each line
    \\  -n, --number             number all output lines
    \\  -s, --squeeze-blank      suppress repeated empty output lines
    \\  -t                       equivalent to -vT
    \\  -T, --show-tabs          display TAB characters as ^I
    \\  -u                       (ignored)
    \\  -v, --show-nonprinting   use ^ and M- notation, except for LFD and TAB
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcat", help, run);
}

const O = enum { all, nonblank, e, ends, number, squeeze, t, tabs, unbuffered, nonprinting, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .s = 'A', .l = "show-all" },
    .{ .id = .nonblank, .s = 'b', .l = "number-nonblank" },
    .{ .id = .e, .s = 'e' },
    .{ .id = .ends, .s = 'E', .l = "show-ends" },
    .{ .id = .number, .s = 'n', .l = "number" },
    .{ .id = .squeeze, .s = 's', .l = "squeeze-blank" },
    .{ .id = .t, .s = 't' },
    .{ .id = .tabs, .s = 'T', .l = "show-tabs" },
    .{ .id = .unbuffered, .s = 'u' },
    .{ .id = .nonprinting, .s = 'v', .l = "show-nonprinting" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Mode = struct {
    number: bool = false,
    nonblank: bool = false,
    squeeze: bool = false,
    ends: bool = false,
    tabs: bool = false,
    show: bool = false,

    fn plain(m: Mode) bool {
        return !(m.number or m.nonblank or m.squeeze or m.ends or m.tabs or m.show);
    }
};

/// Line state, which carries over from one file to the next.
const State = struct {
    num: [20]u8 = ("                   0").*,
    first: usize = 14,
    at_start: bool = true,
    blanks: u32 = 0,
    /// A carriage return held back until the next byte shows whether it ends a line.
    cr: bool = false,
};

var buf: [131072]u8 align(4096) = undefined;

fn run(args: []const []const u8) u8 {
    var m: Mode = .{};
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .all => {
            m.show = true;
            m.ends = true;
            m.tabs = true;
        },
        .nonblank => m.nonblank = true,
        .e => {
            m.show = true;
            m.ends = true;
        },
        .ends => m.ends = true,
        .number => m.number = true,
        .squeeze => m.squeeze = true,
        .t => {
            m.show = true;
            m.tabs = true;
        },
        .tabs => m.tabs = true,
        .unbuffered => {},
        .nonprinting => m.show = true,
        .help => core.help(),
        .version => core.version(),
    };
    const out_stat = sys.fstat(1) catch |e| core.dieErr(1, e, "standard output", .{});
    var st: State = .{};
    var status: u8 = 0;
    const files: []const []const u8 = if (p.operands.items.len > 0) p.operands.items else &.{"-"};
    for (files) |f| {
        const std_in = std.mem.eql(u8, f, "-");
        const fd = if (std_in) 0 else sys.open(f, .{}) catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            status = 1;
            continue;
        };
        defer if (!std_in) sys.close(fd);
        const in_stat = sys.fstat(fd) catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            status = 1;
            continue;
        };
        if (feedsItself(fd, in_stat, out_stat)) {
            core.warn("{f}: input file is output file", .{core.qf(f)});
            status = 1;
            continue;
        }
        const r = if (m.plain()) copy(fd) else format(fd, m, &st);
        r catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            status = 1;
        };
        if (core.out.failed()) return status;
    }
    if (st.cr) core.out.byte('\r');
    return status;
}

/// Whether reading this file would also read what is being appended to it.
fn feedsItself(fd: sys.fd_t, in: sys.Stat, out: sys.Stat) bool {
    if (!out.isReg() or !in.same(out)) return false;
    const pos = sys.seek(fd, 0, .cur) catch return false;
    const end = sys.seek(1, 0, if (sys.isAppend(1)) .end else .cur) catch return false;
    return pos < end;
}

fn copy(fd: sys.fd_t) sys.Error!void {
    sys.adviseSequential(fd);
    // Let the kernel copy between files; anything it refuses goes through the buffer.
    while (true) {
        const n = sys.copyRange(fd, 1, 1 << 30) catch break;
        // /proc files report nothing to copy yet have contents, so reading decides.
        if (n == 0) break;
    }
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) return;
        sys.writeAll(1, buf[0..n]) catch |e| {
            core.out.err = e;
            return;
        };
    }
}

fn format(fd: sys.fd_t, m: Mode, s: *State) sys.Error!void {
    const out = core.out;
    while (true) {
        // What has been formatted is shown before a read that may wait.
        if (out.w.end > 0) out.flush();
        const n = try sys.read(fd, &buf);
        if (n == 0) return;
        if (out.failed()) return;
        var rest: []const u8 = buf[0..n];
        while (rest.len > 0) {
            if (s.cr) {
                s.cr = false;
                if (rest[0] == '\n') out.write("^M") else put(out, '\r', m);
            }
            const eol = std.mem.indexOfScalar(u8, rest, '\n');
            const text = rest[0 .. eol orelse rest.len];
            rest = rest[text.len + @intFromBool(eol != null) ..];
            if (text.len > 0) {
                if (s.at_start and (m.number or m.nonblank)) number(out, s);
                s.at_start = false;
                s.blanks = 0;
                if (m.show or m.tabs) {
                    for (text) |c| put(out, c, m);
                } else if (m.ends and text[text.len - 1] == '\r') {
                    out.write(text[0 .. text.len - 1]);
                    if (eol != null) out.write("^M") else s.cr = true;
                } else out.write(text);
            }
            if (eol == null) break;
            if (s.at_start) {
                s.blanks +|= 1;
                if (m.squeeze and s.blanks > 1) continue;
                if (m.number and !m.nonblank) number(out, s);
            }
            out.write(if (m.ends) "$\n" else "\n");
            s.at_start = true;
        }
    }
}

/// Write the next line number right-aligned in six columns, then a tab. The digits
/// are kept as text and counted up in place, which is cheaper than converting.
fn number(out: *core.Out, s: *State) void {
    var i: usize = s.num.len - 1;
    while (s.num[i] == '9') : (i -= 1) s.num[i] = '0';
    s.num[i] = if (s.num[i] == ' ') '1' else s.num[i] + 1;
    s.first = @min(s.first, i);
    out.write(s.num[s.first..]);
    out.byte('\t');
}

inline fn put(out: *core.Out, c0: u8, m: Mode) void {
    var c = c0;
    if (c == '\t') {
        if (m.tabs) out.write("^I") else out.byte(c);
        return;
    }
    if (!m.show) return out.byte(c);
    if (c >= 128) {
        out.write("M-");
        c -= 128;
    }
    if (c < 32) {
        out.byte('^');
        out.byte(c + 64);
    } else if (c == 127) {
        out.write("^?");
    } else out.byte(c);
}
