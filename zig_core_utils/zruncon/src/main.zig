//! zruncon - run a command in another SELinux security context, as GNU runcon does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zruncon CONTEXT COMMAND [args]
    \\  or:  zruncon [-u USER] [-r ROLE] [-t TYPE] [-l RANGE] COMMAND [args]
    \\Run a program in a different SELinux security context.
    \\With neither CONTEXT nor COMMAND, print the current security context.
    \\
    \\  CONTEXT            Complete security context
    \\  -c, --compute      compute process transition context before modifying
    \\                       (not supported)
    \\  -t, --type=TYPE    type (for same role as parent)
    \\  -u, --user=USER    user identity
    \\  -r, --role=ROLE    role
    \\  -l, --range=RANGE  levelrange
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
    \\Exit status:
    \\  125  if the runcon command itself fails
    \\  126  if COMMAND is found but cannot be invoked
    \\  127  if COMMAND cannot be found
    \\  -    the exit status of COMMAND otherwise
    \\
;

const failed = 125;

pub fn main(i: core.Init) u8 {
    core.write_error_status = failed;
    return core.start(i, "zruncon", help, run);
}

/// Whether the kernel enforces or reports SELinux contexts.
fn enabled() bool {
    var b: [4096]u8 = undefined;
    const list = core.input.readInto(sys.cwd, "/proc/filesystems", &b) catch return false;
    if (std.mem.indexOf(u8, list, "\tselinuxfs\n") == null) return false;
    return if (sys.stat("/sys/fs/selinux/enforce")) |_| true else |_| false;
}

fn run(args: []const []const u8) u8 {
    const O = enum { compute, user, role, type, range, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .role, .s = 'r', .l = "role", .arg = .required },
        .{ .id = .type, .s = 't', .l = "type", .arg = .required },
        .{ .id = .user, .s = 'u', .l = "user", .arg = .required },
        .{ .id = .range, .s = 'l', .l = "range", .arg = .required },
        .{ .id = .compute, .s = 'c', .l = "compute" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.posix = true;
    p.usage_status = failed;
    // User, role, type and range, in the order they have in a context.
    var parts: [4]?[]const u8 = @splat(null);
    var some = false;
    var compute = false;
    while (p.next()) |x| switch (x.id) {
        .user, .role, .type, .range => {
            const i: usize = switch (x.id) {
                .user => 0,
                .role => 1,
                .type => 2,
                else => 3,
            };
            const what = [_][]const u8{ "users", "roles", "types", "levelranges" };
            if (parts[i] != null) core.die(failed, "multiple {s}", .{what[i]});
            parts[i] = x.value;
            some = true;
        },
        .compute => compute = true,
        .help => core.help(),
        .version => core.version(),
    };
    const a = p.operands.items;
    if (a.len == 0) {
        core.out.print("{s}\n", .{current()});
        return 0;
    }
    var command: []const []const u8 = a;
    var context: ?[]const u8 = null;
    if (!some and !compute) {
        context = a[0];
        command = a[1..];
    }
    if (command.len == 0) core.usageErr(failed, "no command specified", .{});
    if (!enabled()) core.die(failed, "{s} may be used only on a SELinux kernel", .{core.name});
    if (compute) core.die(failed, "--compute is not supported", .{});
    const new = context orelse new: {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, current(), "\n"), ':');
        var r: std.ArrayListUnmanaged(u8) = .empty;
        for (parts, 0..) |given, i| {
            const old = if (i < 3) it.next() else if (it.index != null) it.rest() else null;
            const v = given orelse old orelse continue;
            if (i > 0) r.append(core.arena, ':') catch core.oom();
            r.appendSlice(core.arena, v) catch core.oom();
        }
        break :new r.items;
    };
    // The kernel checks the context, and applies it at the next exec.
    set(new) catch |e| core.dieErr(failed, e, "unable to set security context {f}", .{core.qa(new)});
    const e = core.proc.exec(command, core.environ);
    core.fail(e, "{f}", .{core.qf(command[0])});
    return core.proc.execStatus(e);
}

fn set(context: []const u8) sys.Error!void {
    const fd = try sys.open("/proc/thread-self/attr/exec", .{ .mode = .w });
    defer sys.close(fd);
    try sys.writeAll(fd, context);
}

fn current() []const u8 {
    const b = core.alloc(u8, 4096);
    const c = core.input.readInto(sys.cwd, "/proc/thread-self/attr/current", b) catch |e|
        core.dieErr(failed, e, "failed to get current context", .{});
    return std.mem.trimEnd(u8, c, "\x00");
}
