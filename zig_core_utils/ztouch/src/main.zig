//! ztouch - change file timestamps, as GNU touch does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztouch [OPTION]... FILE...
    \\Update the access and modification times of each FILE to the current time.
    \\
    \\A FILE argument that does not exist is created empty, unless -c or -h
    \\is supplied.
    \\
    \\A FILE argument string of - is handled specially and causes touch to
    \\change the times of the file associated with standard output.
    \\
    \\  -a                     change only the access time
    \\  -c, --no-create        do not create any files
    \\  -d, --date=STRING      parse STRING and use it instead of current time
    \\  -f                     (ignored)
    \\  -h, --no-dereference   affect each symbolic link instead of any referenced
    \\                         file
    \\  -m                     change only the modification time
    \\  -r, --reference=FILE   use this file's times instead of current time
    \\  -t [[CC]YY]MMDDhhmm[.ss]  use specified time instead of current time,
    \\                         with a date-time format that differs from -d's
    \\      --time=WORD        specify which time to change:
    \\                         access time (-a): 'access', 'atime', 'use';
    \\                         modification time (-m): 'modify', 'mtime'
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztouch", help, run);
}

const Which = enum { access, modify };

const Toucher = struct {
    access: sys.SetTime = .now,
    modify: sys.SetTime = .now,
    create: bool = true,
    follow: sys.Follow = .follow,

    fn one(t: *const Toucher, f: []const u8) bool {
        const out = std.mem.eql(u8, f, "-");
        var why: ?sys.Error = null;
        var fd: ?sys.fd_t = null;
        // Opening rather than looking first: whether the file is there may change.
        if (!out and t.create and t.follow == .follow) {
            if (sys.open(f, .{ .mode = .w, .create = true, .nonblock = true, .noctty = true })) |x| {
                fd = x;
            } else |e| why = e;
        }
        const r = if (out) sys.futimens(1, t.access, t.modify) else if (fd) |x| sys.futimens(x, t.access, t.modify) else sys.utimensAt(sys.cwd, f, t.access, t.modify, t.follow);
        if (fd) |x| sys.closeChecked(x) catch |e| {
            core.fail(e, "failed to close {f}", .{core.qa(f)});
            return false;
        };
        r catch |e| {
            if (out and e == error.EBADF and !t.create) return true;
            // Why the file could not be opened says more, except of a directory.
            if (why) |w| if (w != error.EISDIR) {
                core.fail(w, "cannot touch {f}", .{core.qa(f)});
                return false;
            };
            if (!t.create and e == error.ENOENT) return true;
            core.fail(e, "setting times of {f}", .{core.qa(f)});
            return false;
        };
        return true;
    }
};

fn run(args: []const []const u8) u8 {
    const O = enum { access, no_create, date, force, no_deref, modify, reference, stamp, time, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .time, .l = "time", .arg = .required },
        .{ .id = .access, .s = 'a' },
        .{ .id = .no_create, .s = 'c', .l = "no-create" },
        .{ .id = .date, .s = 'd', .l = "date", .arg = .required },
        .{ .id = .force, .s = 'f' },
        .{ .id = .modify, .s = 'm' },
        .{ .id = .reference, .s = 'r', .l = "reference", .arg = .required },
        .{ .id = .stamp, .s = 't', .arg = .required },
        .{ .id = .no_deref, .s = 'h', .l = "no-dereference" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var t: Toucher = .{};
    var access = false;
    var modify = false;
    var date: ?[]const u8 = null;
    var reference: ?[]const u8 = null;
    var stamp: ?sys.Time = null;
    const now = sys.now(.real);
    const zone: core.time.Zone = .local();
    while (p.next()) |x| switch (x.id) {
        .access => access = true,
        .modify => modify = true,
        .no_create => t.create = false,
        .date => date = x.value,
        .force => {},
        .no_deref => t.follow = .nofollow,
        .reference => reference = x.value,
        .stamp => stamp = core.date.parseDigits(x.value.?, true, now, zone) orelse
            core.die(1, "invalid date format {f}", .{core.q(x.value.?)}),
        .time => switch (core.opts.choice(Which, "--time", x.value.?, &.{
            .{ "atime", .access }, .{ "access", .access }, .{ "use", .access }, .{ "mtime", .modify }, .{ "modify", .modify },
        }, 1)) {
            .access => access = true,
            .modify => modify = true,
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (stamp != null and (reference != null or date != null))
        core.usageErr(1, "cannot specify times from more than one source", .{});
    if (stamp) |s| {
        t.access = .{ .at = s };
        t.modify = .{ .at = s };
    } else if (reference) |r| {
        const st = sys.statAt(sys.cwd, r, t.follow) catch |e|
            core.dieErr(1, e, "failed to get attributes of {f}", .{core.qa(r)});
        t.access = .{ .at = if (date) |d| parse(d, st.atime, zone) else st.atime };
        t.modify = .{ .at = if (date) |d| parse(d, st.mtime, zone) else st.mtime };
    } else if (date) |d| {
        const a = parse(d, now, zone);
        // "now" in words is no different from no date: it needs only write permission.
        const other: sys.Time = .{ .sec = now.sec, .nsec = now.nsec ^ 1 };
        const is_now = a.order(now) == .eq and parse(d, other, zone).order(other) == .eq;
        if (!is_now) {
            t.access = .{ .at = a };
            t.modify = .{ .at = a };
        }
    }
    if (p.operands.items.len == 0) core.usageErr(1, "missing file operand", .{});
    if (access and !modify) t.modify = .omit;
    if (modify and !access) t.access = .omit;
    var ok = true;
    for (p.operands.items) |f| if (!t.one(f)) {
        ok = false;
    };
    return if (ok) 0 else 1;
}

fn parse(text: []const u8, now: sys.Time, zone: core.time.Zone) sys.Time {
    return core.date.parse(text, now, zone) orelse core.die(1, "invalid date format {f}", .{core.q(text)});
}
