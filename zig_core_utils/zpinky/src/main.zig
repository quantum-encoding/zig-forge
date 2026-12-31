//! zpinky - show information about users, as GNU pinky does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const login = core.digest.login;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zpinky [OPTION]... [USER]...
    \\A lightweight 'finger' program; print user information.
    \\
    \\  -l              produce long format output for the specified USERs
    \\  -b              omit the user's home directory and shell in long format
    \\  -h              omit the user's project file in long format
    \\  -p              omit the user's plan file in long format
    \\  -s              do short format output, this is the default
    \\  -f              omit the line of column headings in short format
    \\  -w              omit the user's full name in short format
    \\  -i              omit the user's full name and remote host in short format
    \\  -q              omit the user's full name, remote host and idle time
    \\                  in short format
    \\      --lookup    accepted, but host names are shown as they are recorded
    \\      --help      display this help and exit
    \\      --version   output version information and exit
    \\
    \\~/.plan and ~/.project are shown only if they are plain files of that user.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpinky", help, run);
}

const O = enum { long, home, project, plan, short, heading, fullname, remote, quick, lookup, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .long, .s = 'l' },
    .{ .id = .home, .s = 'b' },
    .{ .id = .project, .s = 'h' },
    .{ .id = .plan, .s = 'p' },
    .{ .id = .short, .s = 's' },
    .{ .id = .heading, .s = 'f' },
    .{ .id = .fullname, .s = 'w' },
    .{ .id = .remote, .s = 'i' },
    .{ .id = .quick, .s = 'q' },
    .{ .id = .lookup, .l = "lookup" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var show_home = true;
var show_project = true;
var show_plan = true;
var show_fullname = true;
var show_where = true;
var show_idle = true;

fn run(args: []const []const u8) u8 {
    var long = false;
    var heading = true;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .long => long = true,
        .short => long = false,
        .home => show_home = false,
        .project => show_project = false,
        .plan => show_plan = false,
        .heading => heading = false,
        .fullname => show_fullname = false,
        .remote => {
            show_fullname = false;
            show_where = false;
        },
        .quick => {
            show_fullname = false;
            show_where = false;
            show_idle = false;
        },
        .lookup => {},
        .help => core.help(),
        .version => core.version(),
    };
    const names = p.operands.items;
    if (long) {
        if (names.len == 0) core.usageErr(1, "no username specified; at least one must be specified when using -l", .{});
        for (names) |n| describe(n);
        return 0;
    }
    if (heading) {
        out.left("Login", 8);
        if (show_fullname) {
            out.byte(' ');
            out.left("Name", 19);
        }
        out.byte(' ');
        out.left(" TTY", 9);
        if (show_idle) out.write(" Idle  ");
        out.byte(' ');
        out.left("When", login.timeWidth());
        if (show_where) out.write(" Where");
        out.byte('\n');
    }
    const zone: core.time.Zone = .local();
    var r = login.Reader.open(null) catch |e| core.dieErr(1, e, "cannot read login records", .{});
    while (r.next() catch null) |e| {
        if (!e.isPresent()) continue;
        if (names.len > 0) for (names) |n| {
            if (std.mem.eql(u8, n, e.user)) break;
        } else continue;
        entry(&e, zone);
    }
    return 0;
}

fn entry(e: *const login.Entry, zone: core.time.Zone) void {
    const t = login.lookAt(e);
    pad(e.user, 8);
    if (show_fullname) {
        out.byte(' ');
        if (core.users.byName(e.user)) |u| {
            const n = fullName(u);
            pad(n[0..@min(n.len, 19)], 19);
        } else out.right("        ???", 19);
    }
    out.byte(' ');
    out.byte(if (t.writable) |w| (if (w) ' ' else '*') else '?');
    pad(e.line, 8);
    if (show_idle) {
        out.byte(' ');
        var b: [32]u8 = undefined;
        out.left(if (t.used == 0) "?????" else idle(&b, core.sys.now(.real).sec -| t.used), 6);
    }
    var b: [32]u8 = undefined;
    out.byte(' ');
    out.write(login.timeText(&b, zone, e.time));
    if (show_where and e.host.len > 0) out.print(" {f}", .{login.clean(e.host)});
    out.byte('\n');
}

fn pad(s: []const u8, width: usize) void {
    out.print("{f}", .{login.clean(s)});
    if (s.len < width) out.splat(' ', width - s.len);
}

fn idle(b: *[32]u8, seconds: i64) []const u8 {
    if (seconds < 60) return "     ";
    const s: u64 = @intCast(seconds);
    if (s < 86400) return std.fmt.bufPrint(b, "{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60 }) catch unreachable;
    return std.fmt.bufPrint(b, "{d}d", .{s / 86400}) catch unreachable;
}

/// The part of the passwd field before the first comma, where & stands for the login
/// name with a capital.
fn fullName(u: core.users.User) []const u8 {
    const s = std.mem.sliceTo(u.gecos, ',');
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var r: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        if (c != '&') {
            r.append(core.arena, c) catch core.oom();
        } else for (u.name, 0..) |x, i| r.append(core.arena, if (i == 0) std.ascii.toUpper(x) else x) catch core.oom();
    }
    return r.items;
}

fn describe(name: []const u8) void {
    out.write("Login name: ");
    pad(name, 28);
    out.write("In real life:  ");
    const u = core.users.byName(name) orelse {
        out.write("???\n");
        return;
    };
    out.print("{f}\n", .{login.clean(fullName(u))});
    if (show_home) {
        out.write("Directory: ");
        pad(u.home, 29);
        out.print("Shell:  {f}\n", .{login.clean(u.shell)});
    }
    if (show_project) personal(u, ".project", "Project: ");
    if (show_plan) personal(u, ".plan", "Plan:\n");
    out.byte('\n');
}

/// Show a file from someone's home. Run by root, a link there could make this print
/// any file at all, and a pipe could hold it up; so only a plain file of that user.
fn personal(u: core.users.User, name: []const u8, title: []const u8) void {
    const fd = sys.open(core.join(u.home, name), .{ .nonblock = true, .noctty = true, .nofollow = true }) catch return;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return;
    if (!st.isReg() or st.uid != u.uid or st.nlink != 1) return;
    out.write(title);
    var b: [4096]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &b) catch return;
        if (n == 0 or out.failed()) return;
        // Control characters could do things to the terminal of whoever looks.
        for (b[0..n]) |c| out.byte(if ((c < 32 and c != '\n' and c != '\t') or c == 127) '?' else c);
    }
}
