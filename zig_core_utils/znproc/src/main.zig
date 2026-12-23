//! znproc - print the number of processors, as GNU nproc does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: znproc [OPTION]...
    \\Print the number of processing units available to the current process,
    \\which may be less than the number of online processors.
    \\If the OMP_NUM_THREADS or OMP_THREAD_LIMIT environment variables are set,
    \\then they will determine the minimum and maximum returned value respectively.
    \\
    \\      --all        print the number of installed processors
    \\      --ignore=N   if possible, exclude N processing units
    \\      --help       display this help and exit
    \\      --version    output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "znproc", help, run);
}

const O = enum { all, ignore, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .l = "all" },
    .{ .id = .ignore, .l = "ignore", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var all = false;
    var ignore: u64 = 0;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .all => all = true,
        .ignore => ignore = number(o.value.?),
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.usageErr(1, "extra operand {f}", .{core.q(p.operands.items[0])});
    const n = if (all) core.digest.host.cpuInstalled() else available();
    core.out.print("{d}\n", .{if (ignore < n) n - ignore else 1});
    return 0;
}

fn number(s: []const u8) u64 {
    var v: []const u8 = std.mem.trimStart(u8, s, " \t\n\x0b\x0c\r");
    if (v.len > 0 and v[0] == '+') v = v[1..];
    if (v.len == 0) core.die(1, "invalid number: {f}", .{core.q(s)});
    var n: u64 = 0;
    for (v) |c| {
        if (!std.ascii.isDigit(c)) core.die(1, "invalid number: {f}", .{core.q(s)});
        n = std.math.add(u64, n *| 10, c - '0') catch std.math.maxInt(u64);
    }
    return n;
}

/// Processors for this process, with the wishes OpenMP programs respect.
fn available() u64 {
    const limit = openMp("OMP_THREAD_LIMIT") orelse std.math.maxInt(u64);
    if (openMp("OMP_NUM_THREADS")) |n| return @min(n, limit);
    return @min(core.sys.cpuCount(), limit);
}

/// The number in an OpenMP variable; null if there is none above zero. A list,
/// one number for each nesting level, gives its first.
fn openMp(name: []const u8) ?u64 {
    const v = std.mem.trimStart(u8, core.getenv(name) orelse return null, " \t\n\x0b\x0c\r");
    var n: u64 = 0;
    var i: usize = 0;
    while (i < v.len and std.ascii.isDigit(v[i])) : (i += 1) n = n *| 10 +| (v[i] - '0');
    const rest = std.mem.trimStart(u8, v[i..], " \t\n\x0b\x0c\r");
    if (i == 0 or n == 0 or (rest.len > 0 and rest[0] != ',')) return null;
    return n;
}
