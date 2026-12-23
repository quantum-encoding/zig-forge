//! zwho - show who is logged in, as GNU who does.

const std = @import("std");
const core = @import("core");
const login = core.digest.login;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zwho [OPTION]... [ FILE | ARG1 ARG2 ]
    \\Print information about users who are currently logged in.
    \\
    \\  -a, --all         same as -b -d --login -p -r -t -T -u
    \\  -b, --boot        time of last system boot
    \\  -d, --dead        print dead processes
    \\  -H, --heading     print line of column headings
    \\  -l, --login       print system login processes
    \\      --lookup      accepted, but host names are shown as they are recorded
    \\  -m                only hostname and user associated with stdin
    \\  -p, --process     print active processes spawned by init
    \\  -q, --count       all login names and number of users logged on
    \\  -r, --runlevel    print current runlevel
    \\  -s, --short       print only name, line, and time (default)
    \\  -t, --time        print last system clock change
    \\  -T, -w, --mesg    add user's message status as +, - or ?
    \\  -u, --users       list users logged in
    \\      --message     same as -T
    \\      --writable    same as -T
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Without FILE, use systemd's sessions or else /run/utmp. /var/log/wtmp as FILE
    \\shows past logins. If ARG1 ARG2 given, -m presumed: 'am i' or 'mom likes' are
    \\usual.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zwho", help, run);
}

const O = enum { all, boot, dead, heading, login, lookup, mine, process, count, runlevel, short, time, mesg, users, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .s = 'a', .l = "all" },
    .{ .id = .boot, .s = 'b', .l = "boot" },
    .{ .id = .dead, .s = 'd', .l = "dead" },
    .{ .id = .heading, .s = 'H', .l = "heading" },
    .{ .id = .login, .s = 'l', .l = "login" },
    .{ .id = .lookup, .l = "lookup" },
    .{ .id = .mine, .s = 'm' },
    .{ .id = .process, .s = 'p', .l = "process" },
    .{ .id = .count, .s = 'q', .l = "count" },
    .{ .id = .runlevel, .s = 'r', .l = "runlevel" },
    .{ .id = .short, .s = 's', .l = "short" },
    .{ .id = .time, .s = 't', .l = "time" },
    .{ .id = .mesg, .s = 'T', .l = "mesg" },
    .{ .id = .mesg, .s = 'w', .l = "message" },
    .{ .id = .mesg, .l = "writable" },
    .{ .id = .users, .s = 'u', .l = "users" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// Kinds of entries to show.
var want: struct { boot: bool = false, dead: bool = false, login: bool = false, process: bool = false, runlevel: bool = false, time: bool = false, users: bool = false } = .{};
var show_idle = false;
var show_exit = false;
var show_mesg = false;
var short = false;
var zone: core.time.Zone = undefined;

fn run(args: []const []const u8) u8 {
    var heading = false;
    var mine = false;
    var counting = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .all => {
            want = .{ .boot = true, .dead = true, .login = true, .process = true, .runlevel = true, .time = true, .users = true };
            show_mesg = true;
            show_idle = true;
            show_exit = true;
        },
        .boot => want.boot = true,
        .dead => {
            want.dead = true;
            show_idle = true;
            show_exit = true;
        },
        .heading => heading = true,
        .login => {
            want.login = true;
            show_idle = true;
        },
        .lookup => {},
        .mine => mine = true,
        .process => want.process = true,
        .count => counting = true,
        .runlevel => {
            want.runlevel = true;
            show_idle = true;
        },
        .short => short = true,
        .time => want.time = true,
        .mesg => show_mesg = true,
        .users => {
            want.users = true;
            show_idle = true;
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (!want.boot and !want.dead and !want.login and !want.process and !want.runlevel and !want.time and !want.users) {
        want.users = true;
        short = true;
    }
    if (show_exit) short = false;
    const operands = p.operands.items;
    if (operands.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(operands[2])});
    if (operands.len == 2) mine = true;
    const file = if (operands.len == 1) operands[0] else null;

    var r = login.Reader.open(file) catch |e| core.dieErr(1, e, "{f}", .{core.qf(file.?)});
    zone = .local();
    var my_line: []const u8 = "";
    if (!counting) {
        if (heading) line("NAME", ' ', "LINE", "TIME", "IDLE", "PID", "COMMENT", "EXIT");
        if (mine) {
            var b: [4096]u8 = undefined;
            const t = core.digest.host.ttyPath(0, &b) orelse return 0;
            my_line = core.dupe(if (std.mem.startsWith(u8, t, "/dev/")) t[5..] else t);
        }
    }
    var booted: i64 = std.math.minInt(i64);
    var n: usize = 0;
    if (file == null and r.lacksBoot() and !counting) {
        const e: login.Entry = .{ .kind = .boot, .time = core.procfs.bootTime() orelse 0 };
        booted = e.time;
        if (!mine) entry(&e, booted);
    }
    while (r.next() catch |e| core.dieErr(1, e, "{f}", .{core.qf(file orelse "login records")})) |e| {
        // Of a file that was named, everything counts, also the past.
        if (file == null and e.isStale()) continue;
        if (counting) {
            if (!e.isUser()) continue;
            out.print("{s}{f}", .{ if (n > 0) " " else "", login.clean(e.user) });
            n += 1;
            continue;
        }
        if (!mine or std.mem.eql(u8, e.terminal(), my_line)) entry(&e, booted);
        if (e.kind == .boot) booted = e.time;
        if (out.failed()) break;
    }
    if (counting) out.print("\n# users={d}\n", .{n});
    return 0;
}

fn entry(e: *const login.Entry, booted: i64) void {
    var tb: [32]u8 = undefined;
    const time = login.timeText(&tb, zone, e.time);
    var pb: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&pb, "{d}", .{e.pid}) catch unreachable;
    var id_buf: [300]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "id={s}", .{e.id}) catch "id=?";
    switch (e.kind) {
        .user => if (want.users and e.user.len > 0) user(e, time, pid, booted),
        .run_level => if (want.runlevel) {
            const v: u32 = @bitCast(e.pid);
            const now: u8 = @truncate(v);
            const last: u8 = @truncate(v >> 8);
            var a: [16]u8 = undefined;
            var b: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&a, "run-level {c}", .{now}) catch unreachable;
            const before = std.fmt.bufPrint(&b, "last={c}", .{if (last == 'N') 'S' else last}) catch unreachable;
            line("", ' ', name, time, "", "", if (std.ascii.isPrint(last)) before else "", "");
        },
        .boot => if (want.boot) line("", ' ', "system boot", time, "", "", "", ""),
        .new_time => if (want.time) line("", ' ', "clock change", time, "", "", "", ""),
        .init => if (want.process) line("", ' ', e.line, time, "", pid, id, ""),
        .login => if (want.login) line("LOGIN", ' ', e.line, time, "", pid, id, ""),
        .dead => if (want.dead) {
            var b: [40]u8 = undefined;
            const how = std.fmt.bufPrint(&b, "term={d} exit={d}", .{ e.termination, e.exit }) catch unreachable;
            line("", ' ', e.line, time, "", pid, id, how);
        },
        else => {},
    }
}

fn user(e: *const login.Entry, time: []const u8, pid: []const u8, booted: i64) void {
    const t = login.lookAt(e);
    var ib: [16]u8 = undefined;
    const idle = if (t.used == 0) "  ?" else idle: {
        const now = core.sys.now(.real).sec;
        // Before the start of the system nobody can have used it.
        if (t.used <= booted or t.used > now or now - t.used >= 86400) break :idle " old ";
        const s: u64 = @intCast(now - t.used);
        if (s < 60) break :idle "  .  ";
        break :idle std.fmt.bufPrint(&ib, "{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60 }) catch unreachable;
    };
    var hb: [600]u8 = undefined;
    const host = if (e.host.len == 0) "" else std.fmt.bufPrint(&hb, "({s})", .{e.host}) catch "(?)";
    line(e.user, if (t.writable) |w| (if (w) '+' else '-') else '?', e.line, time, idle, pid, host, "");
}

fn line(name: []const u8, mesg: u8, where: []const u8, time: []const u8, idle: []const u8, pid: []const u8, comment: []const u8, how: []const u8) void {
    // Assembled first, as blanks at the end are left out.
    var b: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    pad(&w, name, 8);
    if (show_mesg) w.print(" {c}", .{mesg}) catch {};
    w.writeByte(' ') catch {};
    pad(&w, where, 12);
    w.writeByte(' ') catch {};
    pad(&w, time, login.timeWidth());
    if (show_idle and !short) {
        w.writeByte(' ') catch {};
        pad(&w, idle, 6);
    }
    if (!short) w.print(" {s: >10}", .{pid}) catch {};
    w.writeByte(' ') catch {};
    pad(&w, comment, 8);
    if (show_exit) {
        w.writeByte(' ') catch {};
        pad(&w, how, 12);
    }
    out.write(std.mem.trimEnd(u8, w.buffered(), " "));
    out.byte('\n');
}

fn pad(w: *std.Io.Writer, s: []const u8, width: usize) void {
    w.print("{f}", .{login.clean(s)}) catch {};
    if (s.len < width) w.splatByteAll(' ', width - s.len) catch {};
}
