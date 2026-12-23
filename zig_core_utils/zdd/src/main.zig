//! zdd - copy a file block by block, converting it, as GNU dd does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const tables = @import("tables.zig");

pub const std_options = core.std_options;

const help =
    \\Usage: zdd [OPERAND]...
    \\  or:  zdd OPTION
    \\Copy a file, converting and formatting according to the operands.
    \\
    \\  bs=BYTES        read and write up to BYTES bytes at a time (default: 512);
    \\                  overrides ibs and obs
    \\  cbs=BYTES       convert BYTES bytes at a time
    \\  conv=CONVS      convert the file as per the comma separated symbol list
    \\  count=N         copy only N input blocks
    \\  ibs=BYTES       read up to BYTES bytes at a time (default: 512)
    \\  if=FILE         read from FILE instead of standard input
    \\  iflag=FLAGS     read as per the comma separated symbol list
    \\  obs=BYTES       write BYTES bytes at a time (default: 512)
    \\  of=FILE         write to FILE instead of standard output
    \\  oflag=FLAGS     write as per the comma separated symbol list
    \\  seek=N          (or oseek=N) skip N obs-sized output blocks
    \\  skip=N          (or iseek=N) skip N ibs-sized input blocks
    \\  status=LEVEL    the LEVEL of information to print to standard error;
    \\                  'none' suppresses everything but error messages,
    \\                  'noxfer' suppresses the final transfer statistics,
    \\                  'progress' shows periodic transfer statistics
    \\
    \\N and BYTES may be followed by the following multiplicative suffixes:
    \\c=1, w=2, b=512, kB=1000, K=1024, MB=1000*1000, M=1024*1024, xM=M,
    \\GB=1000*1000*1000, G=1024*1024*1024, and so on for T, P, E, Z, Y, R, Q.
    \\Binary prefixes can be used, too: KiB=K, MiB=M, and so on.
    \\If N ends in 'B', it counts bytes not blocks.
    \\
    \\Each CONV symbol may be:
    \\
    \\  ascii     from EBCDIC to ASCII
    \\  ebcdic    from ASCII to EBCDIC
    \\  ibm       from ASCII to alternate EBCDIC
    \\  block     pad newline-terminated records with spaces to cbs-size
    \\  unblock   replace trailing spaces in cbs-size records with newline
    \\  lcase     change upper case to lower case
    \\  ucase     change lower case to upper case
    \\  sparse    try to seek rather than write all-NUL output blocks
    \\  swab      swap every pair of input bytes
    \\  sync      pad every input block with NULs to ibs-size; when used
    \\            with block or unblock, pad with spaces rather than NULs
    \\  excl      fail if the output file already exists
    \\  nocreat   do not create the output file
    \\  notrunc   do not truncate the output file
    \\  noerror   continue after read errors
    \\  fdatasync  physically write output file data before finishing
    \\  fsync     likewise, but also write metadata
    \\
    \\Each FLAG symbol may be:
    \\
    \\  append    append mode (makes sense only for output; conv=notrunc suggested)
    \\  direct    use direct I/O for data
    \\  directory  fail unless a directory
    \\  dsync     use synchronized I/O for data
    \\  sync      likewise, but also for metadata
    \\  fullblock  accumulate full blocks of input (iflag only)
    \\  nonblock  use non-blocking I/O
    \\  noatime   do not update access time
    \\  nocache   request to drop cache.  See also oflag=sync
    \\  noctty    do not assign controlling terminal from file
    \\  nofollow  do not follow symlinks
    \\
    \\Sending a USR1 signal (INFO on macOS) to a running 'dd' process makes it
    \\print I/O statistics to standard error and then resume copying.
    \\
    \\Options are:
    \\
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdd", help, run);
}

// ── Operands ────────────────────────────────────────────────────────────────

const Conv = enum {
    ascii, ebcdic, ibm, block, unblock, lcase, ucase, sparse, swab, sync,
    excl, nocreat, notrunc, noerror, fdatasync, fsync,
};
const Flag = enum {
    append, direct, directory, dsync, noatime, nocache, noctty, nofollow, nonblock, sync,
    fullblock, count_bytes, skip_bytes, seek_bytes,
};
const Status = enum { default, none, noxfer, progress };

var conv: std.EnumSet(Conv) = .initMany(&.{});
var iflag: std.EnumSet(Flag) = .initMany(&.{});
var oflag: std.EnumSet(Flag) = .initMany(&.{});
var status: Status = .default;
var ibs: usize = 512;
var obs: usize = 512;
var cbs: usize = 0;
/// Whole blocks and the bytes after them.
const Extent = struct { blocks: u64 = 0, bytes: u64 = 0 };
var skip: Extent = .{};
var seek: Extent = .{};
var limit: Extent = .{ .blocks = std.math.maxInt(u64) };

const max_number = std.math.maxInt(i64);
/// Leaves room for the slack around the buffers.
const max_block = max_number - 2 * 65536;

fn known(comptime E: type, e: E) bool {
    if (E != Flag or sys.is_linux) return true;
    return e != .direct and e != .noatime;
}

fn symbol(comptime E: type, s: []const u8, comptime what: []const u8) E {
    if (std.meta.stringToEnum(E, s)) |e| if (known(E, e) and !(E == Status and std.mem.eql(u8, s, "default"))) return e;
    core.usageErr(1, "invalid " ++ what ++ ": {f}", .{core.q(s)});
}

fn symbols(comptime E: type, set: *std.EnumSet(E), list: []const u8, comptime what: []const u8) void {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |s| set.insert(symbol(E, s, what));
}

const Bad = error{ Invalid, Overflow };

/// dd's numbers: digits, a unit, a closing "B", and factors joined by "x".
fn factor(s: []const u8) Bad!u64 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or (s[i] >= '\t' and s[i] <= '\r'))) i += 1;
    if (i < s.len and s[i] == '+') i += 1;
    const first = i;
    var over = false;
    var v: u64 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        v = std.math.mul(u64, v, 10) catch o: {
            over = true;
            break :o std.math.maxInt(u64);
        };
        v = std.math.add(u64, v, s[i] - '0') catch o: {
            over = true;
            break :o std.math.maxInt(u64);
        };
    }
    // A unit alone stands for one of it, but only at the very start.
    if (i == first) {
        if (i != 0 or s.len == 0) return error.Invalid;
        v = 1;
    }
    var power: u32 = 0;
    var base: u64 = 1024;
    if (i < s.len) switch (s[i]) {
        'c' => i += 1,
        'w' => {
            base = 2;
            power = 1;
            i += 1;
        },
        'b' => {
            base = 512;
            power = 1;
            i += 1;
        },
        else => if (std.mem.indexOfScalar(u8, "KMGTPEZYRQ", if (s[i] == 'k') 'K' else s[i])) |k| {
            power = @intCast(k + 1);
            i += 1;
            if (std.mem.startsWith(u8, s[i..], "iB")) {
                i += 2;
            } else if (i < s.len and (s[i] == 'B' or s[i] == 'D')) {
                base = 1000;
                i += 1;
            }
        } else if (i == first) return error.Invalid,
    };
    for (0..power) |_| v = std.math.mul(u64, v, base) catch o: {
        over = true;
        break :o std.math.maxInt(u64);
    };
    if (i < s.len and s[i] == 'B' and i > 0 and s[i - 1] != 'B') i += 1;
    if (i < s.len) {
        if (s[i] != 'x') return error.Invalid;
        const right = factor(s[i + 1 ..]) catch |e| switch (e) {
            error.Invalid => return error.Invalid,
            error.Overflow => o: {
                over = true;
                break :o std.math.maxInt(u64);
            },
        };
        if (v == 0 and std.mem.startsWith(u8, s, "0x"))
            core.warn("warning: {f} is a zero multiplier; use {f} if that is intended", .{ core.q("0x"), core.q("00x") });
        if (v == 0 or right == 0) return 0;
        v = std.math.mul(u64, v, right) catch return error.Overflow;
    }
    return if (over) error.Overflow else v;
}

fn number(s: []const u8, min: u64, max: u64) u64 {
    const r: Bad!u64 = if (factor(s)) |v| (if (v < min) error.Invalid else if (v > max) error.Overflow else v) else |e| e;
    return r catch |e| switch (e) {
        error.Invalid => core.die(1, "invalid number: {f}", .{core.qa(s)}),
        error.Overflow => core.dieErr(1, error.EOVERFLOW, "invalid number: {f}", .{core.qa(s)}),
    };
}

/// A block count, or with a "B" a byte count.
const Count = struct { n: u64, bytes: bool };

fn count(s: []const u8) Count {
    return .{ .n = number(s, 0, max_number), .bytes = std.mem.indexOfScalar(u8, s, 'B') != null };
}

fn extent(c0: ?Count, by_bytes: bool, size: usize) ?Extent {
    const c = c0 orelse return null;
    if (by_bytes or c.bytes) return .{ .blocks = c.n / size, .bytes = c.n % size };
    return .{ .blocks = c.n };
}

fn both(comptime E: type, set: std.EnumSet(E), a: E, b: E) bool {
    return set.contains(a) and set.contains(b);
}

fn run(args: []const []const u8) u8 {
    const O = enum { help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    while (p.next()) |x| switch (x.id) {
        .help => core.help(),
        .version => core.version(),
    };

    var bs: ?usize = null;
    var count_n: ?Count = null;
    var skip_n: ?Count = null;
    var seek_n: ?Count = null;
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    const Key = enum { @"if", of, conv, iflag, oflag, status, ibs, obs, bs, cbs, skip, iseek, seek, oseek, count };
    for (p.operands.items) |a| {
        const eq = std.mem.indexOfScalar(u8, a, '=') orelse a.len;
        const key = std.meta.stringToEnum(Key, a[0..eq]);
        if (eq == a.len or key == null) core.usageErr(1, "unrecognized operand {f}", .{core.qa(a)});
        const v = a[eq + 1 ..];
        switch (key.?) {
            .@"if" => in_path = v,
            .of => out_path = v,
            .conv => symbols(Conv, &conv, v, "conversion"),
            .iflag => symbols(Flag, &iflag, v, "input flag"),
            .oflag => symbols(Flag, &oflag, v, "output flag"),
            .status => {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |s| status = symbol(Status, s, "status level");
            },
            .ibs => ibs = @intCast(number(v, 1, max_block)),
            .obs => obs = @intCast(number(v, 1, max_block)),
            .bs => bs = @intCast(number(v, 1, max_block)),
            .cbs => cbs = @intCast(number(v, 1, std.math.maxInt(i64))),
            .skip, .iseek => skip_n = count(v),
            .seek, .oseek => seek_n = count(v),
            .count => count_n = count(v),
        }
    }
    if (bs) |b| {
        ibs = b;
        obs = b;
    }
    if (oflag.contains(.fullblock)) core.usageErr(1, "invalid output flag: {f}", .{core.q("fullblock")});
    if (extent(skip_n, iflag.contains(.skip_bytes), ibs)) |x| skip = x;
    if (extent(count_n, iflag.contains(.count_bytes), ibs)) |x| limit = x;
    if (extent(seek_n, oflag.contains(.seek_bytes), obs)) |x| seek = x;

    if (cbs == 0) {
        conv.remove(.block);
        conv.remove(.unblock);
    } else {
        // Card images: these imply fixed records once cbs= gives a length.
        if (conv.contains(.ascii)) conv.insert(.unblock);
        if (conv.contains(.ebcdic) or conv.contains(.ibm)) conv.insert(.block);
    }
    if (both(Conv, conv, .ascii, .ebcdic) or both(Conv, conv, .ascii, .ibm) or both(Conv, conv, .ebcdic, .ibm))
        core.die(1, "cannot combine any two of {{ascii,ebcdic,ibm}}", .{});
    if (both(Conv, conv, .block, .unblock)) core.die(1, "cannot combine block and unblock", .{});
    if (both(Conv, conv, .lcase, .ucase)) core.die(1, "cannot combine lcase and ucase", .{});
    if (both(Conv, conv, .excl, .nocreat)) core.die(1, "cannot combine excl and nocreat", .{});
    if (both(Flag, iflag, .direct, .nocache) or both(Flag, oflag, .direct, .nocache))
        core.die(1, "cannot combine direct and nocache", .{});

    var c: Copy = .{
        .one_buffer = bs != null and !converts(),
        .warn_partial = count_n != null and !iflag.contains(.fullblock) and limit.blocks > 0 or
            (skip.blocks > 0 and !iflag.contains(.fullblock)),
    };
    c.openFiles(in_path, out_path);
    stats.start = nanos();
    installSignals();
    const r = c.copy();
    return c.leave(r);
}

fn converts() bool {
    for ([_]Conv{ .ascii, .ebcdic, .ibm, .block, .unblock, .lcase, .ucase, .swab }) |x| if (conv.contains(x)) return true;
    return false;
}

fn openBits(f: std.EnumSet(Flag)) sys.Open {
    return .{
        .append = f.contains(.append),
        .direct = f.contains(.direct),
        .directory = f.contains(.directory),
        .dsync = f.contains(.dsync),
        .noatime = f.contains(.noatime),
        .noctty = f.contains(.noctty),
        .nofollow = f.contains(.nofollow),
        .nonblock = f.contains(.nonblock),
        .sync = f.contains(.sync),
    };
}

// ── Statistics ──────────────────────────────────────────────────────────────

const Stats = struct {
    r_full: u64 = 0,
    r_part: u64 = 0,
    w_full: u64 = 0,
    w_part: u64 = 0,
    truncated: u64 = 0,
    bytes: u64 = 0,
    start: u64 = 0,
    /// Length of the progress line on the terminal, not yet ended.
    line: usize = 0,

    fn print(s: *Stats) void {
        if (status == .none) return;
        var b: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        if (s.line > 0) w.writeByte('\n') catch {};
        s.line = 0;
        w.print("{d}+{d} records in\n{d}+{d} records out\n", .{ s.r_full, s.r_part, s.w_full, s.w_part }) catch {};
        if (s.truncated > 0) w.print("{d} truncated record{s}\n", .{ s.truncated, if (s.truncated == 1) "" else "s" }) catch {};
        sys.writeAll(2, w.buffered()) catch {};
        if (status != .noxfer) s.transfer(null);
    }

    /// The "bytes copied" line; as a line that gets overwritten when `at` is given.
    fn transfer(s: *Stats, at: ?u64) void {
        var b: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        const ns = (at orelse nanos()) -| s.start;
        if (at != null) w.writeByte('\r') catch {};
        const from = w.end;
        s.describe(&w, ns, at != null) catch {};
        const len = w.end - from;
        if (at != null) {
            for (len..@max(len, s.line)) |_| w.writeByte(' ') catch {};
            s.line = len;
        } else w.writeByte('\n') catch {};
        sys.writeAll(2, w.buffered()) catch {};
    }

    fn describe(s: *Stats, w: *std.Io.Writer, ns: u64, whole: bool) std.Io.Writer.Error!void {
        try w.print("{d} byte{s}", .{ s.bytes, if (s.bytes == 1) "" else "s" });
        if (s.bytes >= 1000) {
            try w.writeAll(" (");
            try amount(w, s.bytes, 1, 1000);
            if (s.bytes >= 1024) {
                try w.writeAll(", ");
                try amount(w, s.bytes, 1, 1024);
            }
            try w.writeByte(')');
        }
        try w.writeAll(" copied, ");
        if (whole) try w.print("{d}", .{(ns + 500_000_000) / 1_000_000_000}) else try seconds(w, ns);
        try w.writeAll(" s, ");
        if (ns == 0) return w.writeAll("Infinity B/s");
        try rate(w, @as(u128, s.bytes) * 1_000_000_000, ns);
        try w.writeAll("/s");
    }
};
var stats: Stats = .{};

/// num/den rounded to even.
fn nearest(num: u128, den: u128) u128 {
    const q = num / den;
    const twice = (num % den) * 2;
    return q + @intFromBool(twice > den or (twice == den and q % 2 == 1));
}

/// num/den bytes as "12 B", "1.5 kB" or "10 MiB".
fn amount(w: *std.Io.Writer, num: u128, den0: u128, base: u32) std.Io.Writer.Error!void {
    const letters = "kMGTPEZYRQ";
    var den = den0;
    var e: usize = 0;
    while (num / den >= base and e < letters.len) : (e += 1) den *= base;
    var tenths: ?u128 = null;
    var n: u128 = undefined;
    if (e > 0 and num / den < 10) {
        const t = nearest(num * 10, den);
        if (t < 100) tenths = t;
        n = 10;
    } else {
        n = nearest(num, den);
        if (n == base and e < letters.len) {
            e += 1;
            tenths = 10;
        }
    }
    if (tenths) |t| try w.print("{d}.{d} ", .{ t / 10, t % 10 }) else try w.print("{d} ", .{n});
    if (e > 0) {
        try w.writeByte(if (base == 1024) std.ascii.toUpper(letters[e - 1]) else letters[e - 1]);
        if (base == 1024) try w.writeByte('i');
    }
    try w.writeByte('B');
}

/// num/den bytes a second. Unless the time is a whole number of seconds or divides
/// one, GNU never goes below kB and shows a decimal up to 99.9.
fn rate(w: *std.Io.Writer, num: u128, den0: u128) std.Io.Writer.Error!void {
    if (den0 % 1_000_000_000 == 0 or 1_000_000_000 % den0 == 0) return amount(w, num, den0, 1000);
    const letters = "kMGTPEZYRQ";
    var den = den0 * 1000;
    var e: usize = 0;
    while (num / den >= 1000 and e + 1 < letters.len) : (e += 1) den *= 1000;
    const t = nearest(num * 10, den);
    if (t < 1000) try w.print("{d}.{d}", .{ t / 10, t % 10 }) else try w.print("{d}", .{nearest(num, den)});
    try w.print(" {c}B", .{letters[e]});
}

/// Nanoseconds as seconds in C's "%g" format: six digits, no zeros at the end.
fn seconds(w: *std.Io.Writer, ns: u64) std.Io.Writer.Error!void {
    if (ns == 0) return w.writeByte('0');
    // value = v * 10^x, with v of at most six digits
    var v = ns;
    var x: i32 = -9;
    var pow: u64 = 1;
    while (v / pow >= 1_000_000) : (x += 1) pow *= 10;
    v = @intCast(nearest(v, pow));
    while (v % 10 == 0) : (x += 1) v /= 10;
    var b: [20]u8 = undefined;
    const d = std.fmt.bufPrint(&b, "{d}", .{v}) catch unreachable;
    const top = x + @as(i32, @intCast(d.len)) - 1;
    if (top < -4 or top >= 6) {
        try w.writeByte(d[0]);
        if (d.len > 1) try w.print(".{s}", .{d[1..]});
        return w.print("e{c}{d:0>2}", .{ @as(u8, if (top < 0) '-' else '+'), @abs(top) });
    }
    if (top < 0) {
        try w.writeAll("0.");
        for (0..@intCast(-top - 1)) |_| try w.writeByte('0');
        return w.writeAll(d);
    }
    for (0..@max(d.len, @as(usize, @intCast(top + 1)))) |i| {
        if (i == top + 1) try w.writeByte('.');
        try w.writeByte(if (i < d.len) d[i] else '0');
    }
}

fn nanos() u64 {
    const t = sys.now(.mono);
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + t.nsec;
}

const SIGINT = 2;
const SIGINFO: u32 = if (sys.is_linux) 10 else 29;

fn installSignals() void {
    // On Linux the signal is USR1, which POSIX gives no such meaning.
    if (!(sys.is_linux and core.getenv("POSIXLY_CORRECT") != null) and !sys.isIgnored(SIGINFO))
        sys.onSignal(SIGINFO, .{ .call = onInfo }) catch {};
    if (!sys.isIgnored(SIGINT)) sys.onSignal(SIGINT, .{ .call = onInterrupt }) catch {};
}

// Both print with system calls only, from numbers that are at worst a block old.
fn onInfo(_: c_int) callconv(.c) void {
    stats.print();
}

/// Report, then die of the signal so that the shell sees it.
fn onInterrupt(_: c_int) callconv(.c) void {
    stats.print();
    sys.onSignal(SIGINT, .default) catch {};
    sys.kill(sys.getpid(), SIGINT) catch sys.exit(130);
}

fn endLine() void {
    if (stats.line > 0) sys.writeAll(2, "\n") catch {};
    stats.line = 0;
}

fn problem(e: anyerror, comptime fmt: []const u8, args: anytype) void {
    endLine();
    core.fail(e, fmt, args);
}

// ── Copying ─────────────────────────────────────────────────────────────────

const Copy = struct {
    in: sys.fd_t = 0,
    out: sys.fd_t = 1,
    in_name: []const u8 = "standard input",
    out_name: []const u8 = "standard output",
    /// Blocks are written as read, without collecting them into output blocks.
    one_buffer: bool,
    warn_partial: bool,
    last_read: usize = 0,

    in_buf: []align(page) u8 = &.{},
    out_buf: []align(page) u8 = &.{},
    /// Bytes waiting in `out_buf`.
    held: usize = 0,

    /// Offset of the input, or why it has none.
    in_at: union(enum) { offset: u64, none: sys.Error } = .{ .none = error.ESPIPE },
    final_seek: bool = false,
    /// Something went wrong that did not stop the copy.
    failed: bool = false,

    translate: ?[256]u8 = null,
    newline: u8 = '\n',
    space: u8 = ' ',
    col: usize = 0,
    spaces: usize = 0,
    /// The byte swab has not paired yet.
    odd: ?u8 = null,

    const page = std.heap.page_size_max;
    /// Room before the input for swab to move bytes into.
    const slack = 2;

    fn openFiles(c: *Copy, in_path: ?[]const u8, out_path: ?[]const u8) void {
        if (in_path) |p| {
            c.in_name = p;
            c.in = place(sys.open(p, openBits(iflag)) catch |e| core.dieErr(1, e, "failed to open {f}", .{core.qa(p)}), 0);
        } else setFlags(c.in, iflag, c.in_name);
        c.in_at = if (sys.seek(c.in, 0, .cur)) |o| .{ .offset = o } else |e| .{ .none = e };

        const p = out_path orelse return setFlags(c.out, oflag, c.out_name);
        c.out_name = p;
        const sought = seek.blocks > 0 or seek.bytes > 0;
        const keep = conv.contains(.notrunc);
        const size: ?u64 = s: {
            const n = std.math.mul(u64, seek.blocks, obs) catch break :s null;
            const t = std.math.add(u64, n, seek.bytes) catch break :s null;
            break :s if (t > max_number) null else t;
        };
        if (size == null and !keep)
            core.die(1, "offset too large: cannot truncate to a length of seek={d} ({d}-byte) blocks", .{ seek.blocks, obs });
        var o = openBits(oflag);
        o.create = !conv.contains(.nocreat);
        o.excl = conv.contains(.excl);
        o.trunc = !sought and !keep;
        o.mode = .w;
        // Reading serves only to pass over blocks of a file that cannot seek.
        c.out = (if (sought) r: {
            var rw = o;
            rw.mode = .rw;
            break :r sys.open(p, rw) catch sys.open(p, o);
        } else sys.open(p, o)) catch |e| core.dieErr(1, e, "failed to open {f}", .{core.qa(p)});
        c.out = place(c.out, 1);
        if (sought and !keep) sys.truncate(c.out, size.?) catch |e| {
            // Devices and pipes have no length to set.
            const st = sys.fstat(c.out) catch |x| {
                problem(x, "cannot fstat {f}", .{core.qa(p)});
                c.failed = true;
                return;
            };
            if (st.isReg() or st.isDir()) {
                problem(e, "failed to truncate to {d} bytes in output file {f}", .{ size.?, core.qa(p) });
                c.failed = true;
            }
        };
    }

    /// Give an opened file the standard number `want`. A closed standard input would
    /// otherwise lend its number to the output file.
    fn place(fd: sys.fd_t, want: sys.fd_t) sys.fd_t {
        if (fd == want) return fd;
        sys.dup2(fd, want) catch return fd;
        sys.close(fd);
        return want;
    }

    fn setFlags(fd: sys.fd_t, f: std.EnumSet(Flag), name: []const u8) void {
        if (f.count() == 0) return;
        const o = openBits(f);
        const r: sys.Error!void = r: {
            if (o.directory) {
                const st = sys.fstat(fd) catch |e| break :r e;
                if (!st.isDir()) break :r error.ENOTDIR;
            }
            break :r sys.setFlags(fd, o, true);
        };
        r catch |e| core.dieErr(1, e, "setting flags for {f}", .{core.qa(name)});
    }

    fn buffer(size: usize, comptime what: []const u8) []align(page) u8 {
        return std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(page), size) catch {
            var b: [32]u8 = undefined;
            var w: std.Io.Writer = .fixed(&b);
            amount(&w, size, 1, 1024) catch {};
            core.die(1, "memory exhausted by " ++ what ++ " buffer of size {d} bytes ({s})", .{ size, w.buffered() });
        };
    }
    fn input(c: *Copy) []u8 {
        if (c.in_buf.len == 0) c.in_buf = buffer(ibs + slack, "input");
        return c.in_buf[0..ibs];
    }
    fn output(c: *Copy) []u8 {
        if (c.out_buf.len == 0) c.out_buf = buffer(obs, "output");
        return c.out_buf;
    }

    /// One read, or enough to fill `b` with iflag=fullblock.
    fn read(c: *Copy, b: []u8) sys.Error!usize {
        var n: usize = 0;
        while (n < b.len) {
            const r = sys.read(c.in, b[n..]) catch |e| {
                // Direct reads fail this way at an end that is not block aligned.
                if (e == error.EINVAL and iflag.contains(.direct) and c.last_read > 0 and c.last_read < b.len) break;
                // What came before the error is still good; the error will be back.
                if (n > 0) break;
                return e;
            };
            if (r == 0) break;
            n += r;
            if (!iflag.contains(.fullblock)) break;
        }
        if (n > 0 and n < b.len and c.warn_partial) {
            if (c.last_read > 0 and c.last_read < b.len) {
                if (status != .none) {
                    endLine();
                    core.warn("warning: partial read ({d} byte{s}); suggest iflag=fullblock", .{ c.last_read, if (c.last_read == 1) "" else "s" });
                }
                c.warn_partial = false;
            }
        }
        c.last_read = n;
        return n;
    }

    /// Write one block. Returns how much went out, and the reason if not all did.
    fn write(c: *Copy, b: []const u8) struct { usize, ?sys.Error } {
        if (oflag.contains(.direct) and b.len < obs) {
            // A short last block cannot be written directly.
            sys.setFlags(c.out, .{ .direct = true }, false) catch |e| if (status != .none)
                problem(e, "failed to turn off O_DIRECT: {f}", .{core.qf(c.out_name)});
            oflag.remove(.direct);
            // Direct output reaches the device, so the rest has to as well.
            conv.insert(.fsync);
        }
        c.final_seek = false;
        if (conv.contains(.sparse) and std.mem.allEqual(u8, b, 0)) {
            if (sys.seek(c.out, @intCast(b.len), .cur)) |_| {
                c.final_seek = true;
                return .{ b.len, null };
            } else |_| conv.remove(.sparse);
        }
        var n: usize = 0;
        while (n < b.len) {
            const r = sys.write(c.out, b[n..]) catch |e| return .{ n, e };
            if (r == 0) return .{ n, error.ENOSPC };
            n += r;
        }
        return .{ n, null };
    }

    /// Finish and leave from the middle of the work.
    fn quit(c: *Copy) noreturn {
        core.exit(c.leave(1));
    }

    fn leave(c: *Copy, status0: u8) u8 {
        var r = if (c.failed) 1 else status0;
        if (status == .progress and (conv.contains(.fsync) or conv.contains(.fdatasync))) stats.transfer(nanos());
        var full = conv.contains(.fsync);
        if (conv.contains(.fdatasync)) sys.fdatasync(c.out) catch |e| {
            if (e != error.ENOSYS and e != error.EINVAL) {
                problem(e, "fdatasync failed for {f}", .{core.qa(c.out_name)});
                r = 1;
            }
            full = true;
        };
        if (full) sys.fsync(c.out) catch |e| {
            problem(e, "fsync failed for {f}", .{core.qa(c.out_name)});
            r = 1;
        };
        if (iflag.contains(.nocache)) sys.dropCache(c.in, 0, 0);
        if (oflag.contains(.nocache)) sys.dropCache(c.out, 0, 0);
        sys.closeChecked(c.in) catch |e| {
            problem(e, "closing input file {f}", .{core.qa(c.in_name)});
            return 1;
        };
        // A network file system may report a failed write only here.
        sys.closeChecked(c.out) catch |e| {
            problem(e, "closing output file {f}", .{core.qa(c.out_name)});
            return 1;
        };
        stats.print();
        return r;
    }

    fn advance(c: *Copy, n: u64) void {
        if (c.in_at == .offset) c.in_at.offset +|= n;
    }

    /// Pass over the start of the input or output: by seeking, else by reading.
    /// Returns what could not be passed over.
    fn pass(c: *Copy, is_in: bool, x0: Extent, size: usize) Extent {
        var x = x0;
        const fd = if (is_in) c.in else c.out;
        const name = if (is_in) c.in_name else c.out_name;
        const want: ?u64 = w: {
            const n = std.math.mul(u64, x.blocks, size) catch break :w null;
            const t = std.math.add(u64, n, x.bytes) catch break :w null;
            break :w if (t > max_number) null else t;
        };
        var why: sys.Error = error.EOVERFLOW;
        if (want) |n| {
            if (sys.seek(fd, @intCast(n), .cur)) |_| {
                if (!is_in) return .{};
                const st = sys.fstat(fd) catch |e| core.dieErr(1, e, "cannot fstat {f}", .{core.qa(name)});
                const at = if (c.in_at == .offset) c.in_at.offset else 0;
                c.advance(n);
                if (st.isReg() and st.size > 0 and st.size < at +| n) return .{ .blocks = (at + n - st.size) / size, .bytes = 1 };
                return .{};
            } else |e| why = e;
        }
        if (sys.seek(fd, 0, .end)) |_| {
            // It can seek, just not that far.
            if (is_in) problem(why, "{f}: cannot skip", .{core.qf(name)}) else problem(why, "{f}: cannot seek", .{core.qf(name)});
            c.quit();
        } else |_| {}
        const b = if (is_in) c.input() else c.output();
        var short = false;
        while (x.blocks > 0 or x.bytes > 0) {
            const part = if (x.blocks > 0) b else b[0..@intCast(x.bytes)];
            const n = if (is_in) c.read(part) catch |e| {
                problem(e, "error reading {f}", .{core.qa(name)});
                c.quit();
            } else sys.read(fd, part) catch {
                problem(why, "{f}: cannot seek", .{core.qf(name)});
                c.quit();
            };
            if (n == 0) break;
            if (n < part.len) short = true;
            if (x.blocks > 0) x.blocks -= 1 else x.bytes = 0;
        }
        // Short reads passed over less than was asked for.
        if (is_in and short) x.bytes = @max(x.bytes, 1);
        return x;
    }

    fn copy(c: *Copy) u8 {
        c.prepare();
        if (skip.blocks > 0 or skip.bytes > 0) {
            const left = c.pass(true, skip, ibs);
            if ((left.blocks > 0 or left.bytes > 0) and status != .none) {
                endLine();
                core.warn("{f}: cannot skip to specified offset", .{core.qf(c.in_name)});
            }
        }
        if (seek.blocks > 0 or seek.bytes > 0) {
            var left = c.pass(false, seek, obs);
            if (left.blocks > 0 or left.bytes > 0) {
                const b = c.output();
                @memset(b, 0);
                while (left.blocks > 0 or left.bytes > 0) {
                    _, const e = c.write(if (left.blocks > 0) b else b[0..@intCast(left.bytes)]);
                    if (e) |x| {
                        problem(x, "writing to {f}", .{core.qa(c.out_name)});
                        c.quit();
                    }
                    if (left.blocks > 0) left.blocks -= 1 else left.bytes = 0;
                }
            }
        }
        if (limit.blocks == 0 and limit.bytes == 0) return 0;

        const in = c.input();
        if (!c.one_buffer) _ = c.output();
        const pad: u8 = if (conv.contains(.block) or conv.contains(.unblock)) ' ' else 0;
        const total = limit.blocks +| @intFromBool(limit.bytes > 0);
        var next = stats.start + 1_000_000_000;
        var partial: usize = 0;
        var r: u8 = 0;
        while (stats.r_full + stats.r_part < total) {
            if (status == .progress) {
                const t = nanos();
                if (t >= next) {
                    stats.transfer(t);
                    next += 1_000_000_000;
                }
            }
            // After a failed read the block holds zeros where data is missing.
            if (conv.contains(.sync) and conv.contains(.noerror)) @memset(in, pad);
            const last = stats.r_full + stats.r_part >= limit.blocks;
            var zeros = false;
            var n = c.read(if (last) in[0..@intCast(limit.bytes)] else in) catch |e| n: {
                if (!conv.contains(.noerror) or status != .none) problem(e, "error reading {f}", .{core.qa(c.in_name)});
                // A directory or a closed descriptor fails for ever; GNU's dd loops.
                if (!conv.contains(.noerror) or e == error.EISDIR or e == error.EBADF) {
                    r = 1;
                    break;
                }
                stats.print();
                if (!c.passBadBlock(ibs - partial)) {
                    r = 1;
                    c.in_at = .{ .none = error.ESPIPE };
                }
                if (!conv.contains(.sync) or partial > 0) continue;
                zeros = true;
                break :n 0;
            };
            if (n == 0 and !zeros) break;
            c.advance(n);
            if (n < ibs) {
                stats.r_part += 1;
                partial = n;
                if (conv.contains(.sync)) {
                    @memset(in[n..], pad);
                    n = ibs;
                }
            } else {
                stats.r_full += 1;
                partial = 0;
            }
            if (c.one_buffer) {
                const w, const e = c.write(in[0..n]);
                stats.bytes += w;
                if (e) |x| {
                    problem(x, "error writing {f}", .{core.qa(c.out_name)});
                    return 1;
                }
                if (n == ibs) stats.w_full += 1 else stats.w_part += 1;
            } else c.convert(n);
        }
        return @max(r, c.finish());
    }
    /// Move past input that could not be read.
    fn passBadBlock(c: *Copy, n: usize) bool {
        const e: sys.Error = switch (c.in_at) {
            .none => |e| if (e == error.ESPIPE) return true else e,
            .offset => e: {
                c.advance(n);
                const at = sys.seek(c.in, 0, .cur) catch |e| break :e e;
                if (at == c.in_at.offset) return true;
                const by = @as(i64, @intCast(c.in_at.offset)) - @as(i64, @intCast(at));
                if ((by < 0 or by > n) and status != .none) core.warn("warning: invalid file offset after failed read", .{});
                _ = sys.seek(c.in, by, .cur) catch |e| break :e e;
                return true;
            },
        };
        problem(e, "{f}: cannot seek", .{core.qf(c.in_name)});
        return false;
    }

    // ── Conversions ─────────────────────────────────────────────────────────

    fn prepare(c: *Copy) void {
        var t: [256]u8 = undefined;
        for (&t, 0..) |*x, i| {
            var b: u8 = @intCast(i);
            if (conv.contains(.ascii)) b = tables.ascii[b];
            if (conv.contains(.ucase)) b = std.ascii.toUpper(b);
            if (conv.contains(.lcase)) b = std.ascii.toLower(b);
            if (conv.contains(.ebcdic)) b = tables.ebcdic[b];
            if (conv.contains(.ibm)) b = tables.ibm[b];
            x.* = b;
        }
        for ([_]Conv{ .ascii, .ucase, .lcase, .ebcdic, .ibm }) |x| if (conv.contains(x)) {
            c.translate = t;
        };
        const to: ?[256]u8 = if (conv.contains(.ebcdic)) tables.ebcdic else if (conv.contains(.ibm)) tables.ibm else null;
        if (to) |x| {
            c.newline = x['\n'];
            c.space = x[' '];
        }
    }

    fn convert(c: *Copy, n0: usize) void {
        var n = n0;
        var b: []u8 = c.in_buf[0 .. n + slack];
        if (c.translate) |t| for (b[0..n]) |*x| {
            x.* = t[x.*];
        };
        if (conv.contains(.swab)) {
            const before = c.odd;
            c.odd = null;
            if ((before == null) == (n % 2 == 1)) {
                n -= 1;
                c.odd = b[n];
            }
            // Every other byte moves two places up, so only half of them move.
            var i = n;
            while (i > 1) : (i -= 2) b[i] = b[i - 2];
            if (before) |x| {
                b[1] = x;
                n += 1;
            } else b = b[1..];
        }
        c.records(b[0..n]);
    }

    fn records(c: *Copy, b: []const u8) void {
        if (conv.contains(.block)) {
            for (b) |x| {
                if (x == c.newline) {
                    while (c.col < cbs) : (c.col += 1) c.put(c.space);
                    c.col = 0;
                } else {
                    if (c.col == cbs) stats.truncated += 1 else if (c.col < cbs) c.put(x);
                    c.col += 1;
                }
            }
        } else if (conv.contains(.unblock)) {
            for (b) |x| {
                if (c.col == cbs) {
                    c.col = 0;
                    c.spaces = 0;
                    c.put(c.newline);
                }
                c.col += 1;
                if (x == c.space) {
                    c.spaces += 1;
                } else {
                    while (c.spaces > 0) : (c.spaces -= 1) c.put(c.space);
                    c.put(x);
                }
            }
        } else {
            var rest = b;
            while (rest.len > 0) {
                const n = @min(rest.len, obs - c.held);
                @memcpy(c.out_buf[c.held..][0..n], rest[0..n]);
                c.held += n;
                rest = rest[n..];
                if (c.held == obs) c.block();
            }
        }
    }

    fn put(c: *Copy, b: u8) void {
        c.out_buf[c.held] = b;
        c.held += 1;
        if (c.held == obs) c.block();
    }

    /// Write a full output block.
    fn block(c: *Copy) void {
        const n, const e = c.write(c.out_buf[0..obs]);
        stats.bytes += n;
        if (e) |x| {
            problem(x, "writing to {f}", .{core.qa(c.out_name)});
            if (n > 0) stats.w_part += 1;
            c.quit();
        }
        stats.w_full += 1;
        c.held = 0;
    }

    fn finish(c: *Copy) u8 {
        if (c.odd) |b| c.records(&.{b});
        if (conv.contains(.block) and c.col > 0) while (c.col < cbs) : (c.col += 1) c.put(c.space);
        if (conv.contains(.unblock) and c.col > 0) c.put(c.newline);
        if (c.held > 0) {
            const n, const e = c.write(c.out_buf[0..c.held]);
            stats.bytes += n;
            if (n > 0) stats.w_part += 1;
            if (e) |x| {
                problem(x, "error writing {f}", .{core.qa(c.out_name)});
                return 1;
            }
        }
        // A hole at the very end exists only once the length says so.
        if (c.final_seek) {
            const st = sys.fstat(c.out) catch |e| {
                problem(e, "cannot fstat {f}", .{core.qa(c.out_name)});
                return 1;
            };
            if (st.isReg()) if (sys.seek(c.out, 0, .cur)) |at| {
                if (at > st.size) sys.truncate(c.out, at) catch |e| {
                    problem(e, "failed to truncate to {d} bytes in output file {f}", .{ at, core.qa(c.out_name) });
                    return 1;
                };
            } else |_| {};
        }
        return 0;
    }
};
