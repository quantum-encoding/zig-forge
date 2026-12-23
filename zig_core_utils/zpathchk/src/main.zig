//! zpathchk - tell whether file names are valid or portable, as GNU pathchk does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zpathchk [OPTION]... NAME...
    \\Diagnose invalid or non-portable file names.
    \\
    \\  -p                check for most POSIX systems
    \\  -P                check for empty names and leading "-"
    \\      --portability  check for all POSIX systems (equivalent to -p -P)
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpathchk", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { basic, extra, both, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .basic, .s = 'p' },
        .{ .id = .extra, .s = 'P' },
        .{ .id = .both, .l = "portability" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var basic = false;
    var extra = false;
    while (p.next()) |x| switch (x.id) {
        .basic => basic = true,
        .extra => extra = true,
        .both => {
            basic = true;
            extra = true;
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    var ok = true;
    for (p.operands.items) |f| if (!valid(f, basic, extra)) {
        ok = false;
    };
    return if (ok) 0 else 1;
}

fn portable(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '/';
}

fn valid(f: []const u8, basic: bool, extra: bool) bool {
    if (extra) for (f, 0..) |c, i| if (c == '-' and (i == 0 or f[i - 1] == '/')) {
        core.warn("leading '-' in a component of file name {f}", .{core.qa(f)});
        return false;
    };
    if ((basic or extra) and f.len == 0) {
        core.warn("empty file name", .{});
        return false;
    }
    var exists = false;
    if (basic) {
        for (f, 0..) |c, i| if (!portable(c)) {
            const n = if (core.utf8) std.unicode.utf8ByteSequenceLength(c) catch 1 else 1;
            core.warn("non-portable character {f} in file name {f}", .{ core.q(f[i..@min(f.len, i + n)]), core.qa(f) });
            return false;
        };
    } else if (sys.lstat(f)) |_| {
        exists = true;
    } else |e| if (e != error.ENOENT or f.len == 0) {
        core.fail(e, "{f}", .{core.qf(f)});
        return false;
    }
    // POSIX promises 256 bytes with the terminator and 14 in a component; the
    // systems here give 4096 (1024 on macOS) and 255.
    const whole: usize = if (basic) 256 else if (sys.is_linux) 4096 else 1024;
    if (!exists and f.len >= whole) {
        core.warn("limit {d} exceeded by length {d} of file name {f}", .{ whole - 1, f.len, core.qa(f) });
        return false;
    }
    const part: usize = if (basic) 14 else 255;
    if (!exists) {
        var it = std.mem.tokenizeScalar(u8, f, '/');
        while (it.next()) |c| if (c.len > part) {
            core.warn("limit {d} exceeded by length {d} of file name component {f}", .{ part, c.len, core.q(c) });
            return false;
        };
    }
    return true;
}
