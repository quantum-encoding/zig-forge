//! zfree - show free and used memory, as procps free does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\
    \\Usage:
    \\ zfree [options]
    \\
    \\Options:
    \\ -b, --bytes         show output in bytes
    \\     --kilo          show output in kilobytes
    \\     --mega          show output in megabytes
    \\     --giga          show output in gigabytes
    \\     --tera          show output in terabytes
    \\     --peta          show output in petabytes
    \\ -k, --kibi          show output in kibibytes
    \\ -m, --mebi          show output in mebibytes
    \\ -g, --gibi          show output in gibibytes
    \\     --tebi          show output in tebibytes
    \\     --pebi          show output in pebibytes
    \\ -h, --human         show human-readable output
    \\     --si            use powers of 1000 not 1024
    \\ -l, --lohi          show detailed low and high memory statistics
    \\ -L, --line          show output on a single line
    \\ -t, --total         show total for RAM + swap
    \\ -v, --committed     show committed memory and commit limit
    \\ -s N, --seconds N   repeat printing every N seconds
    \\ -c N, --count N     repeat printing N times, then exit
    \\ -w, --wide          wide output
    \\
    \\     --help     display this help and exit
    \\ -V, --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfree", help, run);
}

const O = enum {
    bytes,
    kilo,
    mega,
    giga,
    tera,
    peta,
    kibi,
    mebi,
    gibi,
    tebi,
    pebi,
    human,
    si,
    lohi,
    line,
    total,
    committed,
    seconds,
    count,
    wide,
    help,
    version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'b', .l = "bytes" },
    .{ .id = .kilo, .l = "kilo" },
    .{ .id = .mega, .l = "mega" },
    .{ .id = .giga, .l = "giga" },
    .{ .id = .tera, .l = "tera" },
    .{ .id = .peta, .l = "peta" },
    .{ .id = .kibi, .s = 'k', .l = "kibi" },
    .{ .id = .mebi, .s = 'm', .l = "mebi" },
    .{ .id = .gibi, .s = 'g', .l = "gibi" },
    .{ .id = .tebi, .l = "tebi" },
    .{ .id = .pebi, .l = "pebi" },
    .{ .id = .human, .s = 'h', .l = "human" },
    .{ .id = .si, .l = "si" },
    .{ .id = .lohi, .s = 'l', .l = "lohi" },
    .{ .id = .line, .s = 'L', .l = "line" },
    .{ .id = .total, .s = 't', .l = "total" },
    .{ .id = .committed, .s = 'v', .l = "committed" },
    .{ .id = .seconds, .s = 's', .l = "seconds", .arg = .required },
    .{ .id = .count, .s = 'c', .l = "count", .arg = .required },
    .{ .id = .wide, .s = 'w', .l = "wide" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

/// Power of `base` that a figure is divided by.
var power: u3 = 1;
var base: u64 = 1024;
var human = false;

fn usage() noreturn {
    core.errOut().write(help);
    core.exit(1);
}

fn usageHint(_: []const []const u8) void {
    usage();
}

fn run(args: []const []const u8) u8 {
    var units: u32 = 0;
    var lohi = false;
    var line = false;
    var total = false;
    var committed = false;
    var wide = false;
    var count: ?u64 = null;
    var pause: ?sys.Time = null;
    var p: P = .init(args, &options);
    p.hint = usageHint;
    while (p.next()) |o| switch (o.id) {
        .bytes, .kilo, .mega, .giga, .tera, .peta, .kibi, .mebi, .gibi, .tebi, .pebi => |u| {
            units += 1;
            if (units > 1) core.die(1, "Multiple unit options don't make sense.", .{});
            const n = @intFromEnum(u);
            const kibi = @intFromEnum(O.kibi);
            power = @intCast(if (n >= kibi) n - kibi + 1 else n);
            if (n >= 1 and n < kibi) base = 1000;
        },
        .human => human = true,
        .si => base = 1000,
        .lohi => lohi = true,
        .line => line = true,
        .total => total = true,
        .committed => committed = true,
        .wide => wide = true,
        .seconds => pause = interval(o.value.?),
        .count => count = times(o.value.?),
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) usage();

    var left: ?u64 = count orelse if (pause == null) 1 else null;
    while (true) {
        const m = core.digest.sysinfo.Memory.read() catch |e| core.dieErr(1, e, "cannot read /proc/meminfo", .{});
        if (line) {
            out.write("SwapUse");
            put(m.swap_total -| m.swap_free);
            out.write(" CachUse");
            put(m.buffers + m.cache);
            out.write("  MemUse");
            put(m.used());
            out.write(" MemFree");
            put(m.free);
            out.write(" \n");
        } else {
            out.write(if (wide)
                "               total        used        free      shared     buffers       cache   available\n"
            else
                "               total        used        free      shared  buff/cache   available\n");
            row("Mem:", &.{ m.total, m.used(), m.free, m.shared });
            if (wide) {
                put(m.buffers);
                put(m.cache);
            } else put(m.buffers + m.cache);
            put(m.available);
            out.byte('\n');
            if (lohi) {
                row("Low:", &.{ m.low_total, m.low_total -| m.low_free, m.low_free });
                out.byte('\n');
                row("High:", &.{ m.high_total, m.high_total -| m.high_free, m.high_free });
                out.byte('\n');
            }
            const swap_used = m.swap_total -| m.swap_free;
            row("Swap:", &.{ m.swap_total, swap_used, m.swap_free });
            out.byte('\n');
            if (total) {
                row("Total:", &.{ m.total + m.swap_total, m.used() + swap_used, m.free + m.swap_free });
                out.byte('\n');
            }
            if (committed) {
                row("Comm:", &.{ m.commit_limit, m.committed, m.commit_limit -| m.committed });
                out.byte('\n');
            }
        }
        if (left) |*n| {
            n.* -= 1;
            if (n.* == 0) return 0;
        }
        if (!line) out.byte('\n');
        out.flush();
        if (out.failed()) return 0;
        var t = pause orelse sys.Time{ .sec = 1 };
        while (!sys.sleep(&t)) if (t.sec == 0 and t.nsec == 0) break;
    }
}

fn interval(s: []const u8) sys.Time {
    // Negative ones have a message of their own.
    const digits = std.mem.trimStart(u8, s, "-");
    const t = core.time.parseDuration(digits);
    // A plain number only: "1m" is no number of seconds.
    if (t == null or !std.ascii.isDigit(digits[digits.len - 1]) and digits[digits.len - 1] != '.')
        core.die(1, "seconds argument failed: '{s}': Invalid argument", .{s});
    if (digits.len < s.len or (t.?.sec == 0 and t.?.nsec == 0)) core.die(1, "seconds argument `{s}' is not positive number", .{s});
    return t.?;
}

fn times(s: []const u8) u64 {
    const n = std.fmt.parseInt(i64, s, 10) catch |e| {
        if (e == error.Overflow) core.die(1, "failed to parse count argument: '{s}': Numerical result out of range", .{s});
        core.die(1, "failed to parse count argument: '{s}'", .{s});
    };
    if (n < 1) core.die(1, "failed to parse count argument: '{s}': Numerical result out of range", .{s});
    return @intCast(n);
}

fn row(name: []const u8, values: []const u64) void {
    out.left(name, 8);
    for (values, 0..) |v, i| {
        // The name's column already holds the first separator.
        if (i == 0) figure(v, 12) else put(v);
    }
}

fn put(kb: u64) void {
    figure(kb, 12);
}

fn figure(kb: u64, width: usize) void {
    var b: [40]u8 = undefined;
    out.right(scaled(&b, kb), width);
}

fn scaled(b: []u8, kb: u64) []const u8 {
    const bytes = @as(u128, kb) * 1024;
    if (!human) return std.fmt.bufPrint(b, "{d}", .{bytes / pow(power)}) catch unreachable;
    // The first unit in which the figure takes at most four characters.
    const first = std.fmt.bufPrint(b, "{d}B", .{bytes}) catch unreachable;
    if (first.len <= 4) return first;
    const suffix = if (base == 1024) "i" else "";
    for (1..7) |n| {
        const div = pow(@intCast(n));
        const letter = "KMGTPE"[n - 1];
        const value = @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(div));
        var t: [40]u8 = undefined;
        const fine = std.fmt.bufPrint(&t, "{d:.1}{c}", .{ value, letter }) catch unreachable;
        if (fine.len <= 4) return std.fmt.bufPrint(b, "{s}{s}", .{ fine, suffix }) catch unreachable;
        const plain = std.fmt.bufPrint(&t, "{d}{c}", .{ bytes / div, letter }) catch unreachable;
        if (plain.len <= 4 or n == 6) return std.fmt.bufPrint(b, "{s}{s}", .{ plain, suffix }) catch unreachable;
    }
    unreachable;
}

fn pow(n: u3) u128 {
    var r: u128 = 1;
    for (0..n) |_| r *= base;
    return r;
}
