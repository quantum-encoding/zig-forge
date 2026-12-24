//! Running other programs, and signal names.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Status GNU tools use when a command cannot be run.
pub fn execStatus(e: sys.Error) u8 {
    return if (e == error.ENOENT) 127 else 126;
}

fn argvZ(args: []const []const u8) [:null]?[*:0]const u8 {
    const v = core.arena.allocSentinel(?[*:0]const u8, args.len, null) catch core.oom();
    for (args, v) |a, *p| p.* = core.dupeZ(a);
    return v;
}

/// Become `args[0]`, searched in PATH as execvp does; returns why it failed.
/// `env` is the new environment, whose PATH is not used for the search.
pub fn exec(args: []const []const u8, env: [:null]const ?[*:0]const u8) sys.Error {
    const v = argvZ(args);
    return execPath(args[0], v, env, core.getenv("PATH") orelse "/bin:/usr/bin");
}

/// Like `exec` with an explicit search path and prepared arguments.
pub fn execPath(file: []const u8, argv: [:null]?[*:0]const u8, env: [:null]const ?[*:0]const u8, path: []const u8) sys.Error {
    if (file.len == 0) return error.ENOENT;
    if (std.mem.indexOfScalar(u8, file, '/') != null) return execOne(file, argv, env);
    // glibc does not search for a name that no file can have; macOS does.
    if (sys.is_linux and file.len > 255) return error.ENAMETOOLONG;
    var denied = false;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |d| {
        var b: [4096]u8 = undefined;
        // An empty element means the current directory.
        const p = std.fmt.bufPrint(&b, "{s}{s}{s}", .{ d, if (d.len > 0) "/" else "", file }) catch continue;
        switch (execOne(p, argv, env)) {
            error.EACCES => denied = true,
            error.ENOENT, error.ENOTDIR, error.ESTALE, error.ENODEV, error.ETIMEDOUT, error.ENAMETOOLONG => {},
            else => |e| return e,
        }
    }
    return if (denied) error.EACCES else error.ENOENT;
}

fn execOne(path: []const u8, argv: [:null]?[*:0]const u8, env: [:null]const ?[*:0]const u8) sys.Error {
    const e = sys.execve(path, argv.ptr, env.ptr);
    if (e != error.ENOEXEC) return e;
    // A script without "#!" is run by the shell.
    const v = core.arena.allocSentinel(?[*:0]const u8, argv.len + 1, null) catch return error.ENOMEM;
    v[0] = "/bin/sh";
    v[1] = core.dupeZ(path);
    for (argv[@min(1, argv.len)..], v[2..]) |a, *d| d.* = a;
    return sys.execve("/bin/sh", v.ptr, env.ptr);
}

/// Run a command and wait. A command that cannot start gives its exec error.
pub fn run(args: []const []const u8) sys.Error!sys.Exit {
    const v = argvZ(args);
    // The child reports an exec failure through a pipe that closes on success.
    const p = try sys.pipe();
    const pid = sys.fork() catch |e| {
        sys.close(p[0]);
        sys.close(p[1]);
        return e;
    };
    if (pid == 0) {
        const e = execPath(args[0], v, core.environ, core.getenv("PATH") orelse "/bin:/usr/bin");
        const code: u16 = @intFromError(@as(anyerror, e));
        sys.writeAll(p[1], std.mem.asBytes(&code)) catch {};
        sys.exit(127);
    }
    sys.close(p[1]);
    var code: u16 = 0;
    const n = sys.readFull(p[0], std.mem.asBytes(&code)) catch 0;
    sys.close(p[0]);
    const w = try sys.wait(pid, .{}, false);
    if (n == 2) return @as(sys.Error, @errorCast(@errorFromInt(code)));
    return w.?.exit;
}

const linux_signals = [_]struct { []const u8, u8 }{
    .{ "HUP", 1 },   .{ "INT", 2 },   .{ "QUIT", 3 },   .{ "ILL", 4 },   .{ "TRAP", 5 },
    .{ "ABRT", 6 },  .{ "BUS", 7 },   .{ "FPE", 8 },    .{ "KILL", 9 },  .{ "USR1", 10 },
    .{ "SEGV", 11 }, .{ "USR2", 12 }, .{ "PIPE", 13 },  .{ "ALRM", 14 }, .{ "TERM", 15 },
    .{ "STKFLT", 16 }, .{ "CHLD", 17 }, .{ "CONT", 18 }, .{ "STOP", 19 }, .{ "TSTP", 20 },
    .{ "TTIN", 21 }, .{ "TTOU", 22 }, .{ "URG", 23 },   .{ "XCPU", 24 }, .{ "XFSZ", 25 },
    .{ "VTALRM", 26 }, .{ "PROF", 27 }, .{ "WINCH", 28 }, .{ "POLL", 29 }, .{ "PWR", 30 },
    .{ "SYS", 31 },  .{ "IOT", 6 },   .{ "CLD", 17 },   .{ "IO", 29 },
};
const darwin_signals = [_]struct { []const u8, u8 }{
    .{ "HUP", 1 },   .{ "INT", 2 },   .{ "QUIT", 3 },   .{ "ILL", 4 },   .{ "TRAP", 5 },
    .{ "ABRT", 6 },  .{ "EMT", 7 },   .{ "FPE", 8 },    .{ "KILL", 9 },  .{ "BUS", 10 },
    .{ "SEGV", 11 }, .{ "SYS", 12 },  .{ "PIPE", 13 },  .{ "ALRM", 14 }, .{ "TERM", 15 },
    .{ "URG", 16 },  .{ "STOP", 17 }, .{ "TSTP", 18 },  .{ "CONT", 19 }, .{ "CHLD", 20 },
    .{ "TTIN", 21 }, .{ "TTOU", 22 }, .{ "IO", 23 },    .{ "XCPU", 24 }, .{ "XFSZ", 25 },
    .{ "VTALRM", 26 }, .{ "PROF", 27 }, .{ "WINCH", 28 }, .{ "INFO", 29 }, .{ "USR1", 30 },
    .{ "USR2", 31 }, .{ "IOT", 6 },
};
/// Names with their numbers on this system; aliases come last.
pub const signals = if (sys.is_linux) linux_signals else darwin_signals;

/// Highest signal number: Linux has real-time signals up to 64.
pub const max_signal: u8 = if (sys.is_linux) 64 else 31;

pub fn sig(comptime n: []const u8) u8 {
    const t = if (sys.is_linux) linux_signals else darwin_signals;
    inline for (t) |x| if (comptime std.mem.eql(u8, x[0], n)) return x[1];
    @compileError("unknown signal " ++ n);
}

pub fn signalName(n: u8) ?[]const u8 {
    const t = if (sys.is_linux) &linux_signals else &darwin_signals;
    for (t) |x| if (x[1] == n) return x[0];
    return null;
}

/// A signal given as a number, a name, or "SIG" and a name, in any case.
pub fn parseSignal(s: []const u8) ?u8 {
    if (s.len > 0 and std.ascii.isDigit(s[0])) {
        const v = std.fmt.parseInt(u8, s, 10) catch return null;
        return if (v <= max_signal) v else null;
    }
    const n = if (std.ascii.startsWithIgnoreCase(s, "SIG")) s[3..] else s;
    if (std.ascii.eqlIgnoreCase(n, "EXIT")) return 0;
    const t = if (sys.is_linux) &linux_signals else &darwin_signals;
    for (t) |x| if (std.ascii.eqlIgnoreCase(x[0], n)) return x[1];
    if (sys.is_linux and n.len >= 5) {
        const min = std.ascii.startsWithIgnoreCase(n, "RTMIN");
        if (min or std.ascii.startsWithIgnoreCase(n, "RTMAX")) {
            const base: i32 = if (min) 34 else 64;
            const d: i32 = if (n.len == 5) 0 else std.fmt.parseInt(i32, n[5..], 10) catch return null;
            const v = std.math.add(i32, base, d) catch return null;
            return if (v >= 34 and v <= 64) @intCast(v) else null;
        }
    }
    return null;
}
