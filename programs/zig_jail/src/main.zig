//! zig-jail runs a program under a profile: own namespaces and root directory, limits, no
//! capabilities, and a filter for its system calls.
//!
//! The order in the first process of the jail: mounts, limits, descriptors, capabilities,
//! no_new_privs, then in the program's own process the filter and execve. A step that fails
//! ends the run, so the program never starts with less than its profile says.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const profiles = @import("profile.zig");
const seccomp = @import("seccomp.zig");
const namespace = @import("namespace.zig");
const capabilities = @import("capabilities.zig");
const s = @import("sys.zig");
const check = s.check;

comptime {
    if (!builtin.is_test and (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64)) @compileError("zig-jail is for Linux on x86_64");
}

const VERSION = "3.0.0";
const default_dir = "/etc/zig-jail/profiles";

const usage =
    \\Usage: zig-jail --profile=NAME [options] -- COMMAND [ARGUMENTS...]
    \\
    \\  --profile=NAME          profile to run under
    \\  --profile-dir=DIR       where profiles are (default: /etc/zig-jail/profiles)
    \\  --bind=SRC:DST[:ro]     show the host's SRC as DST, writable without :ro
    \\  --help, --version
    \\
    \\Exit: the command's code, 128 + its signal, 124 when its time is over,
    \\125 when the jail could not be made, 127 when the command could not be run.
    \\
;

const EXIT_TIME = 124;
const EXIT_JAIL = 125;
const EXIT_EXEC = 127;

pub fn main(init: std.process.Init.Minimal) void {
    const code = run(init) catch |e| blk: {
        std.debug.print("zig-jail: {t}\n", .{e});
        break :blk EXIT_JAIL;
    };
    linux.exit_group(code);
}

const Args = struct {
    profile: []const u8,
    dir: []const u8 = default_dir,
    binds: []const namespace.Bind = &.{},
    command: []const [:0]const u8,
};

fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8) !Args {
    var profile: ?[]const u8 = null;
    var dir: []const u8 = default_dir;
    var binds: std.ArrayList(namespace.Bind) = .empty;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            const name = profile orelse return error.ProfileMissing;
            if (!profiles.validName(name)) return error.InvalidProfileName;
            if (i + 1 == args.len or args[i + 1].len == 0) return error.CommandMissing;
            return .{ .profile = name, .dir = dir, .binds = binds.items, .command = args[i + 1 ..] };
        } else if (std.mem.cutPrefix(u8, arg, "--profile=")) |v| {
            if (profile != null) return error.TwoProfiles;
            profile = v;
        } else if (std.mem.cutPrefix(u8, arg, "--profile-dir=")) |v| {
            dir = v;
        } else if (std.mem.cutPrefix(u8, arg, "--bind=")) |v| {
            try binds.append(arena, try namespace.Bind.parse(arena, v));
        } else return error.UnknownOption;
    }
    return error.CommandMissing;
}

fn run(init: std.process.Init.Minimal) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = arena_state.allocator();
    var list: std.ArrayList([:0]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    while (it.next()) |a| try list.append(arena, a);
    if (list.items.len == 1) {
        if (std.mem.eql(u8, list.items[0], "--help")) {
            std.debug.print(usage, .{});
            return 0;
        }
        if (std.mem.eql(u8, list.items[0], "--version")) {
            std.debug.print("zig-jail {s}\n", .{VERSION});
            return 0;
        }
    }
    const args = parseArgs(arena, list.items) catch |e| {
        std.debug.print(usage, .{});
        return e;
    };
    // AT_SECURE. With rights that its caller hasn't, the caller's choices here would be a way to them.
    if (std.c.getauxval(23) != 0) return error.MustNotBeSetuid;

    const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.json", .{ args.dir, args.profile }, 0);
    const file = try s.fd(linux.open(path, .{ .CLOEXEC = true }, 0), path);
    const text = try s.readAll(file, try arena.alloc(u8, 1 << 20));
    if (text.len == 1 << 20) return error.ProfileTooLong;
    _ = linux.close(file);
    const profile = try profiles.parse(arena, text);
    const limits = &profile.limits;

    const as_root = linux.geteuid() == 0;
    const keep = capabilities.mask(profile.capabilities.keep);
    // In a user namespace they would hold for nothing that the profile means.
    if (keep != 0 and !as_root) return error.KeptCapabilitiesNeedRoot;
    if (!as_root and linux.getuid() != linux.geteuid()) return error.MustNotBeSetuid;

    const env = std.c.environ;
    var job: Job = .{
        .profile = &profile,
        .filter = try seccomp.build(arena, &profile, .{ .data_limit_only = !as_root and limits.max_memory_mb != null }),
        .keep = keep,
        .view = .{
            .profile = &profile,
            .binds = args.binds,
            .home = home(if (std.c.getenv("HOME")) |h| std.mem.span(h) else ""),
            .zero = as_root or limits.max_memory_mb == null,
            .scratch_mb = limits.max_memory_mb orelse 1024,
        },
        .as_root = as_root,
        .uid = linux.geteuid(),
        .gid = linux.getegid(),
        .command = args.command,
        .env = @ptrCast(env),
        .path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin",
        .ready = undefined,
    };

    // The jail's 0, 1 and 2 must not become files that it opens itself.
    for (0..3) |n| if (linux.errno(linux.fcntl(@intCast(n), linux.F.GETFD, 0)) == .BADF) {
        const f = try s.fd(linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0), "/dev/null");
        if (f != @as(i32, @intCast(n))) return error.UnexpectedDescriptor;
    };
    _ = try check(linux.pipe2(&job.ready, .{ .CLOEXEC = true }), "pipe");

    var group: ?Cgroup = null;
    if (as_root and (limits.max_memory_mb != null or limits.max_processes != null)) group = try Cgroup.create(arena, limits);
    defer if (group) |*g| g.remove();

    var flags: usize = linux.CLONE.NEWNS | linux.CLONE.NEWPID | linux.CLONE.NEWIPC | linux.CLONE.NEWUTS;
    if (!as_root) flags |= linux.CLONE.NEWUSER;
    if (profile.namespaces.network == .none) flags |= linux.CLONE.NEWNET;
    const pid = try s.fd(linux.syscall5(.clone, flags | @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0), "making the namespaces");
    if (pid == 0) {
        const code = first(arena, &job) catch |e| blk: {
            std.debug.print("zig-jail: {t}\n", .{e});
            break :blk EXIT_JAIL;
        };
        linux.exit_group(code);
    }
    // From here an error must not leave the jail running: its first process dies with this one.
    _ = linux.close(job.ready[0]);
    if (group) |*g| try g.add(pid);
    if (try check(linux.write(job.ready[1], "x", 1), "pipe") != 1) return error.ShortWrite;
    _ = linux.close(job.ready[1]);

    var over = false;
    if (limits.max_execution_time_sec) |sec| over = !try waitFor(pid, sec);
    if (over) {
        _ = linux.kill(pid, .KILL);
        std.debug.print("zig-jail: time is over\n", .{});
    }
    const status = try wait(pid);
    if (over) return EXIT_TIME;
    if (status == 128 + @as(u8, @intFromEnum(linux.SIG.SYS))) std.debug.print("zig-jail: ended by a system call that the profile doesn't allow\n", .{});
    return status;
}

fn home(dir: []const u8) ?[]const u8 {
    return if (std.fs.path.isAbsolute(dir)) dir else null;
}

/// False when the time is over first.
fn waitFor(pid: i32, sec: u32) !bool {
    const f = try s.fd(linux.pidfd_open(pid, 0), "pidfd_open");
    defer _ = linux.close(f);
    const end = try now() + @as(u64, sec) * 1000;
    while (true) {
        const t = try now();
        if (t >= end) return false;
        var fds = [1]linux.pollfd{.{ .fd = f, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&fds, 1, @intCast(@min(end - t, 1 << 30)));
        if (linux.errno(rc) == .INTR) continue;
        if (try check(rc, "poll") == 1) return true;
    }
}

/// Milliseconds.
fn now() !u64 {
    var ts: linux.timespec = undefined;
    _ = try check(linux.clock_gettime(.MONOTONIC, &ts), "clock");
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn wait(pid: i32) !u8 {
    while (true) {
        var status: u32 = 0;
        // Zig 0.17 wants the status signed.
        const rc = linux.wait4(pid, @ptrCast(&status), 0, null);
        if (linux.errno(rc) == .INTR) continue;
        const got = try s.fd(rc, "wait");
        if (pid > 0 and got != pid) continue;
        return exitCode(status);
    }
}

fn exitCode(status: u32) u8 {
    const signal: u8 = @intCast(status & 0x7f);
    return if (signal == 0) @intCast(status >> 8 & 0xff) else 128 + signal;
}

const Job = struct {
    profile: *const profiles.Profile,
    filter: []const seccomp.Insn,
    keep: u64,
    view: namespace.View,
    as_root: bool,
    uid: u32,
    gid: u32,
    command: []const [:0]const u8,
    env: [*:null]const ?[*:0]const u8,
    path: []const u8,
    ready: [2]i32,
};

/// The first process of the jail: when it ends, for whatever reason, the kernel ends all others.
fn first(arena: std.mem.Allocator, job: *Job) !u8 {
    _ = linux.close(job.ready[1]);
    // Until the parent has put this process under its limits. Nothing to read: the parent is gone.
    _ = try check(linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0), "prctl");
    var byte: [1]u8 = undefined;
    if ((try s.readAll(job.ready[0], &byte)).len != 1) return error.ParentGone;

    if (!job.as_root) {
        var buf: [64]u8 = undefined;
        try s.put("/proc/self/setgroups", "deny");
        try s.put("/proc/self/uid_map", try std.fmt.bufPrint(&buf, "{d} {d} 1", .{ job.uid, job.uid }));
        try s.put("/proc/self/gid_map", try std.fmt.bufPrint(&buf, "{d} {d} 1", .{ job.gid, job.gid }));
    }
    try namespace.enter(arena, &job.view);
    const argv = try arena.allocSentinel(?[*:0]const u8, job.command.len, null);
    for (job.command, argv) |a, *slot| slot.* = a.ptr;
    const exe = try find(arena, job.command[0], job.path);

    try setLimits(&job.profile.limits, job.as_root);
    _ = try check(linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0), "close_range");
    try capabilities.reduce(job.keep);
    _ = try check(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0), "no_new_privs");
    // The program has the same user and could write to this process's memory through /proc.
    _ = try check(linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0), "prctl");
    // Giving up capabilities may have unset it.
    var sig: i32 = 0;
    _ = try check(linux.prctl(@intFromEnum(linux.PR.GET_PDEATHSIG), @intFromPtr(&sig), 0, 0, 0), "prctl");
    if (sig != @intFromEnum(linux.SIG.KILL)) return error.DeathSignalLost;

    const pid = try s.fd(linux.syscall5(.clone, @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0), "fork");
    if (pid == 0) {
        try seccomp.install(job.filter);
        // The profile holds here too, and few allow what std.debug.print uses.
        _ = linux.execve(exe, argv.ptr, job.env);
        const message = "zig-jail: the command could not be run\n";
        _ = linux.write(2, message, message.len);
        linux.exit_group(EXIT_EXEC);
    }
    // Orphans in the jail become this process's children.
    while (true) {
        var status: u32 = 0;
        const rc = linux.wait4(-1, @ptrCast(&status), 0, null);
        if (linux.errno(rc) == .INTR) continue;
        if (try s.fd(rc, "wait") == pid) return exitCode(status);
    }
}

fn find(arena: std.mem.Allocator, name: [:0]const u8, path: []const u8) ![:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |d| {
        if (d[0] != '/') continue;
        const full = try std.mem.concatWithSentinel(arena, u8, &.{ d, "/", name }, 0);
        if (linux.errno(linux.access(full, linux.X_OK)) == .SUCCESS) return full;
    }
    return error.CommandNotFound;
}

fn setLimits(l: *const profiles.Profile.Limits, as_root: bool) !void {
    const set = struct {
        fn set(what: linux.rlimit_resource, soft: u64, hard: u64) !void {
            var old: linux.rlimit = undefined;
            _ = try check(linux.prlimit(0, what, null, &old), "getrlimit");
            const new: linux.rlimit = .{ .cur = @min(soft, old.max), .max = @min(hard, old.max) };
            _ = try check(linux.prlimit(0, what, &new, null), "setrlimit");
        }
    }.set;
    // With 1 the kernel writes no core and doesn't start the host's handler for one either.
    try set(.CORE, 1, 1);
    if (l.max_open_files) |n| try set(.NOFILE, n, n);
    // The signal at the first limit can be caught, the one at the second can't.
    if (l.max_cpu_time_sec) |n| try set(.CPU, n, @as(u64, n) + 1);
    if (as_root) return;
    if (l.max_memory_mb) |n| try set(.DATA, @as(u64, n) << 20, @as(u64, n) << 20);
    // The jail's first process counts too.
    if (l.max_processes) |n| try set(.NPROC, @as(u64, n) + 1, @as(u64, n) + 1);
}

/// For root, whom the per-user limit on processes doesn't hold, and for the memory of all
/// processes together.
const Cgroup = struct {
    path: [:0]const u8,
    arena: std.mem.Allocator,

    fn create(arena: std.mem.Allocator, l: *const profiles.Profile.Limits) !Cgroup {
        const g: Cgroup = .{ .arena = arena, .path = try std.fmt.allocPrintSentinel(arena, "/sys/fs/cgroup/zig-jail.{d}", .{linux.getpid()}, 0) };
        _ = try check(linux.mkdir(g.path, 0o755), g.path);
        errdefer g.remove();
        if (l.max_processes) |n| try g.set("pids.max", @as(u64, n) + 1);
        if (l.max_memory_mb) |n| {
            try g.set("memory.max", @as(u64, n) << 20);
            // Not there on a kernel without swap accounting, where the limit would only move pages.
            try g.set("memory.swap.max", 0);
            try g.set("memory.oom.group", 1);
        }
        return g;
    }

    fn set(g: *const Cgroup, name: []const u8, value: u64) !void {
        var buf: [32]u8 = undefined;
        const path = try std.mem.concatWithSentinel(g.arena, u8, &.{ g.path, "/", name }, 0);
        try s.put(path, try std.fmt.bufPrint(&buf, "{d}", .{value}));
    }

    fn add(g: *const Cgroup, pid: i32) !void {
        try g.set("cgroup.procs", @intCast(pid));
    }

    fn remove(g: *const Cgroup) void {
        // Empty by now: the jail's first process has been waited for, and it ends after all others.
        _ = check(linux.rmdir(g.path), g.path) catch {};
    }
};

test "arguments: what isn't known is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try parseArgs(a, &.{ "--profile=x", "--bind=/a:/b:ro", "--profile-dir=/p", "--", "c", "--profile=y" });
    try std.testing.expectEqualStrings("x", ok.profile);
    try std.testing.expectEqualStrings("/p", ok.dir);
    try std.testing.expect(ok.binds[0].readonly);
    try std.testing.expectEqual(@as(usize, 2), ok.command.len);
    const cases = [_]struct { args: []const [:0]const u8, err: anyerror }{
        .{ .args = &.{}, .err = error.CommandMissing },
        .{ .args = &.{ "--", "c" }, .err = error.ProfileMissing },
        .{ .args = &.{ "--profile=x", "--" }, .err = error.CommandMissing },
        .{ .args = &.{ "--profile=x", "c" }, .err = error.UnknownOption },
        .{ .args = &.{ "--profile=x", "--bin=/a:/b", "--", "c" }, .err = error.UnknownOption },
        .{ .args = &.{ "--profile=x", "--bind=/a:/b:RO", "--", "c" }, .err = error.InvalidBind },
        .{ .args = &.{ "--profile=x", "--profile=y", "--", "c" }, .err = error.TwoProfiles },
        .{ .args = &.{ "--profile=../x", "--", "c" }, .err = error.InvalidProfileName },
    };
    for (cases) |c| try std.testing.expectError(c.err, parseArgs(a, c.args));
}

test "exit codes" {
    try std.testing.expectEqual(@as(u8, 3), exitCode(3 << 8));
    try std.testing.expectEqual(@as(u8, 137), exitCode(9));
    try std.testing.expectEqual(@as(u8, 139), exitCode(11 | 0x80));
}

test {
    _ = profiles;
    _ = seccomp;
    _ = namespace;
    _ = capabilities;
}
