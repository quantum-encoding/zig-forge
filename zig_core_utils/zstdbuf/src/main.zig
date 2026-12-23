//! zstdbuf - run a command with another buffering of its output, as GNU stdbuf does.
//!
//! GNU's loads a library into the command that changes its C streams. These utilities
//! have no C streams: they read the variable that is set here themselves, and other
//! programs are not affected.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zstdbuf OPTION... COMMAND
    \\Run COMMAND, with modified buffering operations for its standard streams.
    \\
    \\This works only for the utilities that belong with this one, and there for
    \\standard output: they read input as it comes, and send each error message at
    \\once. Other programs, C programs among them, ignore it; if COMMAND seems to be
    \\one, a warning says so.
    \\
    \\Mandatory arguments to long options are mandatory for short options too.
    \\  -i, --input=MODE   adjust standard input stream buffering
    \\  -o, --output=MODE  adjust standard output stream buffering
    \\  -e, --error=MODE   adjust standard error stream buffering
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
    \\If MODE is 'L' the corresponding stream will be line buffered.
    \\This option is invalid with standard input.
    \\
    \\If MODE is '0' the corresponding stream will be unbuffered.
    \\
    \\Otherwise MODE is a number which may be followed by one of the following:
    \\KB 1000, K 1024, MB 1000*1000, M 1024*1024, and so on for G,T,P,E.
    \\Binary prefixes can be used, too: KiB=K, MiB=M, and so on.
    \\In this case the corresponding stream will be fully buffered with the buffer
    \\size set to MODE bytes, up to 64 MiB. A utility may still send output before it
    \\waits for more input.
    \\
    \\Exit status: 125 if zstdbuf itself fails, 126 if COMMAND cannot be run, 127 if
    \\COMMAND cannot be found, otherwise the exit status of COMMAND.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zstdbuf", help, run);
}

const O = enum { input, output, @"error", help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .input, .s = 'i', .l = "input", .arg = .required },
    .{ .id = .output, .s = 'o', .l = "output", .arg = .required },
    .{ .id = .@"error", .s = 'e', .l = "error", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const failed = 125;
const names = [_][]const u8{ "_STDBUF_I", "_STDBUF_O", "_STDBUF_E" };

fn run(args: []const []const u8) u8 {
    core.write_error_status = failed;
    var modes: [3]?[]const u8 = @splat(null);
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = failed;
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
        else => |k| {
            const v = std.mem.trimStart(u8, o.value.?, " \t\n\x0b\x0c\r");
            if (k == .input and std.mem.eql(u8, v, "L")) core.usageErr(failed, "line buffering stdin is meaningless", .{});
            modes[@intFromEnum(k)] = mode(v) catch |e| {
                if (e == error.EINVAL) core.die(failed, "invalid mode {f}", .{core.q(o.value.?)});
                core.dieErr(failed, e, "invalid mode {f}", .{core.q(o.value.?)});
            };
        },
    };
    const command = p.operands.items;
    if (command.len == 0) core.usageErr(failed, "missing operand", .{});
    if (modes[0] == null and modes[1] == null and modes[2] == null)
        core.usageErr(failed, "you must specify a buffering mode option", .{});

    var env: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    outer: for (core.environ) |e| {
        const s = std.mem.span(e.?);
        for (names, modes) |n, m| {
            if (m != null and s.len > n.len and s[n.len] == '=' and std.mem.startsWith(u8, s, n)) continue :outer;
        }
        env.append(core.arena, e) catch core.oom();
    }
    for (names, modes) |n, m| if (m) |v| {
        env.append(core.arena, core.dupeZ(std.mem.concat(core.arena, u8, &.{ n, "=", v }) catch core.oom())) catch core.oom();
    };
    const all = core.arena.dupeSentinel(?[*:0]const u8, env.items, null) catch core.oom();

    if (find(command[0])) |file| if (!isOurs(file))
        core.warn("warning: {f} is not one of these utilities, so this may have no effect", .{core.q(command[0])});
    const e = core.proc.exec(command, all);
    core.fail(e, "failed to run command {f}", .{core.qa(command[0])});
    return core.proc.execStatus(e);
}

/// "L", or a number of bytes in digits alone.
fn mode(s: []const u8) sys.Error![]const u8 {
    if (std.mem.eql(u8, s, "L")) return s;
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return error.EINVAL;
    const n = std.fmt.parseInt(u64, s[0..i], 10) catch return error.EOVERFLOW;
    var unit: u64 = 1;
    if (i < s.len) {
        const power = std.mem.indexOfScalar(u8, "KMGTPEZYRQ", if (s[i] == 'k') 'K' else s[i]) orelse return error.EINVAL;
        const rest = s[i + 1 ..];
        const base: u64 = if (rest.len == 0 or std.mem.eql(u8, rest, "iB")) 1024 else if (std.mem.eql(u8, rest, "B")) 1000 else return error.EINVAL;
        for (0..power + 1) |_| unit = std.math.mul(u64, unit, base) catch return error.EOVERFLOW;
    }
    const v = std.math.mul(u64, n, unit) catch return error.EOVERFLOW;
    return std.fmt.allocPrint(core.arena, "{d}", .{v}) catch core.oom();
}

/// The file that running `name` would start, or null if there is none.
fn find(name: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        sys.access(sys.cwd, name, .{ .x = true }) catch return null;
        return name;
    }
    var it = std.mem.splitScalar(u8, core.getenv("PATH") orelse "/bin:/usr/bin", ':');
    while (it.next()) |d| {
        const p = if (d.len == 0) name else core.join(d, name);
        const st = sys.stat(p) catch continue;
        if (!st.isReg()) continue;
        sys.access(sys.cwd, p, .{ .x = true }) catch continue;
        return p;
    }
    return null;
}

/// Whether the file holds the mark of the shared foundation. One that cannot be
/// read is taken for foreign; one that is not there is left for exec to report.
fn isOurs(path: []const u8) bool {
    const fd = sys.open(path, .{ .nonblock = true }) catch |e| return e == error.ENOENT;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return false;
    if (!st.isReg()) return true;
    const mark = core.stdbuf_marker;
    var b: [65536]u8 = undefined;
    var kept: usize = 0;
    while (true) {
        const n = sys.read(fd, b[kept..]) catch return false;
        if (n == 0) return false;
        const have = b[0 .. kept + n];
        if (std.mem.indexOf(u8, have, mark) != null) return true;
        // The mark may lie across two reads.
        kept = @min(mark.len - 1, have.len);
        std.mem.copyForwards(u8, b[0..kept], have[have.len - kept ..]);
    }
}
