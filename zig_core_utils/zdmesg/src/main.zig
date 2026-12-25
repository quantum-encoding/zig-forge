//! dmesg: show and control the kernel's log. The forms of records are in kmsg.zig.

const std = @import("std");
const core = @import("core");
const kmsg = @import("kmsg");
const sys = core.sys;
const linux = std.os.linux;

pub const std_options = core.std_options;

const help =
    \\Usage: zdmesg [OPTION]...
    \\Show or control the log of the kernel.
    \\
    \\  -C, --clear                clear the log
    \\  -c, --read-clear           show the log, then clear it
    \\  -D, --console-off          no more messages on the console
    \\  -E, --console-on           messages on the console again
    \\  -n, --console-level LEVEL  only messages more urgent than LEVEL on the console
    \\  -F, --file FILE            read FILE, in the form of syslog(2)
    \\  -K, --kmsg-file FILE       read FILE, in the form of /dev/kmsg
    \\  -S, --syslog               use syslog(2) even if there is /dev/kmsg
    \\  -s, --buffer-size SIZE     how much to ask syslog(2) for
    \\  -w, --follow               wait for more
    \\  -W, --follow-new           wait, and show only what is new
    \\
    \\  -f, --facility LIST        only these facilities
    \\  -l, --level LIST           only these levels; "err+" adds the more urgent ones,
    \\                             "+err" the less urgent
    \\  -k, --kernel               only messages of the kernel
    \\  -u, --userspace            only messages of programs
    \\      --since TIME, --until TIME  only from or up to a time, as `date -d` takes it
    \\
    \\  -d, --show-delta           with the time since the message before
    \\  -e, --reltime              times as minutes and differences
    \\  -H, --human                the same as -e; there is no pager
    \\  -J, --json                 as JSON
    \\  -L, --color[=WHEN]         in colours: auto, always or never
    \\  -P, --nopager              accepted, as there never is one
    \\  -r, --raw                  with the number in front, as in the log
    \\  -T, --ctime                times of day; wrong after the system has slept
    \\  -t, --notime               no times
    \\      --time-format FORMAT   delta, reltime, ctime, notime, iso or raw
    \\      --noescape             bytes that cannot be printed as they are
    \\  -x, --decode               with facility and level as words
    \\      --help                 display this help and exit
    \\  -V, --version              output version information and exit
    \\
;

const Id = enum { clear, read_clear, off, on, console, file, kmsg_file, syslog, size, follow, follow_new, facility, level, kernel, user, since, until, delta, reltime, human, json, color, nopager, raw, ctime, notime, format, noescape, decode, help, version };
const Format = enum { stamp, delta, reltime, ctime, notime, iso, raw };
const Parser = core.opts.Parser(Id);

var format: Format = .stamp;
var show_delta = false;
var raw = false;
var decoded = false;
var json = false;
var color = false;
var escape = true;
var levels: ?u32 = null;
var facilities: ?u32 = null;
var since: ?i128 = null;
var until: ?i128 = null;
/// When the system started, in microseconds since 1970.
var boot: i128 = 0;
var zone: core.time.Zone = undefined;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdmesg", help, run);
}

// ── The kernel ──────────────────────────────────────────────────────────────

const Action = enum(usize) { read_all = 3, read_clear = 4, clear = 5, console_off = 6, console_on = 7, console_level = 8, size = 10 };

/// syslog(2), which `core.sys` does not have.
fn control(a: Action, buf: []u8, n: usize) sys.Error!usize {
    if (!sys.is_linux) return error.ENOSYS;
    const r = linux.syscall3(.syslog, @intFromEnum(a), @intFromPtr(buf.ptr), n);
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return core.errno.from(@enumFromInt(@as(u16, @intCast(-s))));
    return r;
}

/// The moment the system started, by the clock that also runs while it sleeps.
fn bootTime() i128 {
    const now = micros(sys.now(.real));
    if (!sys.is_linux) return now;
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.BOOTTIME, &ts) != 0) return now - micros(sys.now(.mono));
    return now - (@as(i128, ts.sec) * 1000000 + @divTrunc(ts.nsec, 1000));
}

fn micros(t: sys.Time) i128 {
    return @as(i128, t.sec) * 1000000 + t.nsec / 1000;
}

fn run(args: []const []const u8) u8 {
    var p: Parser = .init(args, &.{
        .{ .id = .clear, .s = 'C', .l = "clear" },
        .{ .id = .read_clear, .s = 'c', .l = "read-clear" },
        .{ .id = .off, .s = 'D', .l = "console-off" },
        .{ .id = .on, .s = 'E', .l = "console-on" },
        .{ .id = .console, .s = 'n', .l = "console-level", .arg = .required },
        .{ .id = .file, .s = 'F', .l = "file", .arg = .required },
        .{ .id = .kmsg_file, .s = 'K', .l = "kmsg-file", .arg = .required },
        .{ .id = .syslog, .s = 'S', .l = "syslog" },
        .{ .id = .size, .s = 's', .l = "buffer-size", .arg = .required },
        .{ .id = .follow, .s = 'w', .l = "follow" },
        .{ .id = .follow_new, .s = 'W', .l = "follow-new" },
        .{ .id = .facility, .s = 'f', .l = "facility", .arg = .required },
        .{ .id = .level, .s = 'l', .l = "level", .arg = .required },
        .{ .id = .kernel, .s = 'k', .l = "kernel" },
        .{ .id = .user, .s = 'u', .l = "userspace" },
        .{ .id = .since, .l = "since", .arg = .required },
        .{ .id = .until, .l = "until", .arg = .required },
        .{ .id = .delta, .s = 'd', .l = "show-delta" },
        .{ .id = .reltime, .s = 'e', .l = "reltime" },
        .{ .id = .human, .s = 'H', .l = "human" },
        .{ .id = .json, .s = 'J', .l = "json" },
        .{ .id = .color, .s = 'L', .l = "color", .arg = .optional },
        .{ .id = .nopager, .s = 'P', .l = "nopager" },
        .{ .id = .raw, .s = 'r', .l = "raw" },
        .{ .id = .ctime, .s = 'T', .l = "ctime" },
        .{ .id = .notime, .s = 't', .l = "notime" },
        .{ .id = .format, .l = "time-format", .arg = .required },
        .{ .id = .noescape, .l = "noescape" },
        .{ .id = .decode, .s = 'x', .l = "decode" },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .s = 'V', .l = "version" },
    });
    var act: ?Action = null;
    var console: usize = 0;
    var file: ?[]const u8 = null;
    var kmsg_file: ?[]const u8 = null;
    var syslog = false;
    var follow = false;
    var only_new = false;
    var size: usize = 0;
    var when: enum { auto, always, never } = .auto;
    zone = .local();
    while (p.next()) |o| switch (o.id) {
        .clear, .read_clear, .off, .on, .console => {
            if (act != null) core.usageErr(1, "only one of --clear, --read-clear, --console-off, --console-on and --console-level can be given", .{});
            act = switch (o.id) {
                .clear => .clear,
                .read_clear => .read_clear,
                .off => .console_off,
                .on => .console_on,
                else => .console_level,
            };
            // The kernel counts from 1 and shows what is below the number.
            if (o.id == .console) console = 1 + (kmsg.find(&kmsg.levels, o.value.?) orelse core.die(1, "unknown level '{s}'", .{o.value.?}));
        },
        .file => file = o.value,
        .kmsg_file => kmsg_file = o.value,
        .syslog => syslog = true,
        .size => size = @intCast(@min(core.size.parse(o.value.?, &.{}) catch core.usageErr(1, "invalid buffer size: {f}", .{core.q(o.value.?)}), 64 << 20)),
        .follow => follow = true,
        .follow_new => {
            follow = true;
            only_new = true;
        },
        .facility => facilities = list(&kmsg.facilities, "facility", o.value.?),
        .level => levels = list(&kmsg.levels, "level", o.value.?),
        .kernel => facilities = (facilities orelse 0) | 1,
        .user => facilities = (facilities orelse 0) | 0xfffffe,
        .since => since = moment(o.value.?),
        .until => until = moment(o.value.?),
        .delta => show_delta = true,
        .reltime, .human => format = .reltime,
        .json => json = true,
        // "-L=always" is taken as well as "-Lalways".
        .color => when = if (o.value) |v| core.opts.choice(@TypeOf(when), "--color", if (o.short) std.mem.trimStart(u8, v, "=") else v, &.{ .{ "auto", .auto }, .{ "always", .always }, .{ "never", .never } }, 1) else .auto,
        .nopager => {},
        .raw => raw = true,
        .ctime => format = .ctime,
        .notime => format = .notime,
        .format => format = std.meta.stringToEnum(Format, o.value.?) orelse core.die(1, "unknown time format: {s}", .{o.value.?}),
        .noescape => escape = false,
        .decode => decoded = true,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.usageErr(1, "bad usage", .{});
    if (raw and decoded) core.die(1, "options --raw and --decode cannot be combined", .{});
    if (raw and (json or show_delta or format != .stamp)) core.die(1, "--raw shows the log as it is, without other forms of time or --json", .{});
    if (file != null and kmsg_file != null) core.usageErr(1, "only one of --file and --kmsg-file can be given", .{});
    if (follow and (json or file != null or kmsg_file != null or act != null)) core.usageErr(1, "--follow goes with the log of the running kernel only", .{});
    if (act != null and act != .read_clear and (file != null or kmsg_file != null)) core.usageErr(1, "a file cannot be controlled", .{});
    color = when == .always or when == .auto and sys.isatty(1) and core.getenv("NO_COLOR") == null;
    boot = bootTime();

    if (act) |a| if (a != .read_clear) {
        _ = control(a, &.{}, console) catch |e|
            core.dieErr(1, e, "{s}", .{if (a == .clear) "clear kernel buffer failed" else "klogctl failed"});
        return 0;
    };
    if (json) core.out.write("{\n   \"dmesg\": [");
    if (kmsg_file orelse file) |f| {
        const all = core.input.readFile(f) catch |e| core.dieErr(1, e, "cannot open {s}", .{f});
        if (kmsg_file != null) kmsgText(all) else syslogText(all);
    } else if (act == null and !syslog and device(follow, only_new)) {
        // Shown as it was read.
    } else {
        if (follow) core.die(1, "--follow needs /dev/kmsg", .{});
        if (size == 0) size = control(.size, &.{}, 0) catch 0;
        if (size < 4096) size = 16384;
        const buf = core.alloc(u8, size);
        const n = control(if (act == .read_clear) .read_clear else .read_all, buf, buf.len) catch |e| core.dieErr(1, e, "read kernel buffer failed", .{});
        syslogText(buf[0..@min(n, buf.len)]);
    }
    if (json) core.out.write(if (count == 0) "\n   ]\n}\n" else "\n      }\n   ]\n}\n");
    return 0;
}

fn list(comptime names: []const []const u8, comptime what: []const u8, s: []const u8) u32 {
    var bad: []const u8 = "";
    return kmsg.parseList(names, s, &bad) orelse core.die(1, "unknown " ++ what ++ " '{s}'", .{bad});
}

fn moment(s: []const u8) i128 {
    const t = core.date.parse(s, sys.now(.real), zone) orelse core.die(1, "invalid time value \"{s}\"", .{s});
    return micros(t);
}

// ── Where records come from ─────────────────────────────────────────────────

fn syslogText(all: []const u8) void {
    var it: kmsg.Syslog = .{ .rest = all };
    while (it.next()) |r| {
        show(r);
        if (core.out.failed()) return;
    }
}

fn kmsgText(all: []const u8) void {
    var it: kmsg.KmsgFile = .{ .rest = all };
    while (it.next()) |r| {
        show(r);
        if (core.out.failed()) return;
    }
}

/// Read /dev/kmsg; each read gives one record. False if that cannot be done.
fn device(follow: bool, only_new: bool) bool {
    if (!sys.is_linux) return false;
    const fd = sys.open("/dev/kmsg", .{ .nonblock = !follow }) catch return false;
    defer sys.close(fd);
    _ = sys.seek(fd, 0, if (only_new) .end else .data) catch {};
    var buf: [8192]u8 = undefined;
    var any = false;
    while (true) {
        const n = sys.read(fd, &buf) catch |e| switch (e) {
            // Older records were overwritten; the next read goes on after the gap.
            error.EPIPE => continue,
            error.EAGAIN => return true,
            else => {
                if (!any) return false;
                core.dieErr(1, e, "read kernel buffer failed", .{});
            },
        };
        if (n == 0) return true;
        any = true;
        if (kmsg.parseKmsg(buf[0..n])) |r| show(r);
        if (follow) core.out.flush();
        if (core.out.failed()) return true;
    }
}

// ── Showing them ────────────────────────────────────────────────────────────

var count: usize = 0;
/// Time of the message before, for differences.
var last: u64 = 0;
/// The minute that --reltime wrote out last.
var minute: ?i128 = null;

const paint = struct {
    const off = "\x1b[0m";
    const time = "\x1b[32m";
    const subsystem = "\x1b[33m";
};

fn wanted(r: *const kmsg.Record) bool {
    // Without a number there is nothing to choose by.
    if (levels) |s| if (r.priority) |p| {
        if (s >> p.level & 1 == 0) return false;
    } else return false;
    if (facilities) |s| if (r.priority) |p| {
        if (s >> @intCast(p.facility) & 1 == 0) return false;
    } else return false;
    const at = boot + r.time;
    if (since) |t| if (at < t) return false;
    if (until) |t| if (at > t) return false;
    return true;
}

fn show(r: kmsg.Record) void {
    // Differences are to the message before, shown or not.
    defer last = r.time;
    if (!wanted(&r)) return;
    defer count += 1;
    var decode_buffer: [8192]u8 = undefined;
    var x = r;
    if (r.coded) {
        const room = if (r.text.len > decode_buffer.len) core.alloc(u8, r.text.len) else &decode_buffer;
        x.text = kmsg.decode(room, r.text);
    }
    if (json) return showJson(&x);
    const o = core.out;
    const w = &o.w;
    if (raw) {
        if (r.coded) {
            if (r.priority) |p| o.print("<{d}>", .{p.number()});
            o.print("[{d: >5}.{d:0>6}] ", .{ r.time / 1000000, r.time % 1000000 });
            caller(&x);
            text(w, x.text, 0);
        } else text(w, r.raw, 0);
        return o.byte('\n');
    }
    if (x.text.len == 0) return o.byte('\n');

    var head: [160]u8 = undefined;
    var h: std.Io.Writer = .fixed(&head);
    var indent: usize = 0;
    if (decoded) if (x.priority) |p| {
        o.print("{s: <6}:{s: <6}: ", .{ kmsg.facilities[p.facility], kmsg.levels[p.level] });
        indent += @max(6, kmsg.facilities[p.facility].len) + 9;
    };
    stamp(&h, &x);
    if (h.end > 0) {
        if (color) o.write(paint.time);
        o.write(h.buffered());
        if (color) o.write(paint.off);
        indent += h.end;
    }
    if (x.caller) |c| {
        caller(&x);
        indent += @max(8, c.len) + 3;
    }
    if (color) colored(w, &x, indent) else text(w, x.text, indent);
    o.byte('\n');
}

fn caller(r: *const kmsg.Record) void {
    const c = r.caller orelse return;
    core.out.write("[");
    if (c.len < 8) core.out.splat(' ', 8 - c.len);
    text(&core.out.w, c, 0);
    core.out.write("] ");
}

fn text(w: *std.Io.Writer, s: []const u8, indent: usize) void {
    if (escape) return kmsg.writeText(w, s, core.utf8, indent) catch {};
    var rest = s;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |k| {
        w.writeAll(rest[0 .. k + 1]) catch {};
        w.splatByteAll(' ', indent) catch {};
        rest = rest[k + 1 ..];
    }
    w.writeAll(rest) catch {};
}

fn difference(r: *const kmsg.Record) f64 {
    const d = if (last == 0) 0 else @as(i64, @intCast(@min(r.time, 1 << 62))) - @as(i64, @intCast(@min(last, 1 << 62)));
    return @as(f64, @floatFromInt(d)) / 1000000;
}

/// The time in front of a message, with the space after it.
fn stamp(w: *std.Io.Writer, r: *const kmsg.Record) void {
    write(w, r, difference(r)) catch {};
}

fn write(w: *std.Io.Writer, r: *const kmsg.Record, delta: f64) std.Io.Writer.Error!void {
    const at = boot + r.time;
    const wall: sys.Time = .{ .sec = @intCast(std.math.clamp(@divFloor(at, 1000000), 0, 253402300799)), .nsec = @intCast(@mod(at, 1000000) * 1000) };
    const m = zone.tm(wall);
    switch (format) {
        .notime => return if (show_delta) w.print("[<{d: >12.6}>] ", .{delta}),
        .delta => return w.print("[<{d: >12.6}>] ", .{delta}),
        .reltime => {
            const now = @divFloor(at, 60000000);
            if (minute == null or minute.? != now) {
                minute = now;
                return w.print("[{s}{d: >2} {d:0>2}:{d:0>2}] ", .{ core.time.month_names[m.month - 1][0..3], m.day, m.hour, m.min });
            }
            var b: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "{s}{d:.6}", .{ if (delta < 0) "" else "+", delta }) catch "";
            return w.print("[{s: >11}] ", .{s});
        },
        .ctime => try w.print("[{s} {s} {d: >2} {d:0>2}:{d:0>2}:{d:0>2} {d}", .{ core.time.day_names[m.wday][0..3], core.time.month_names[m.month - 1][0..3], m.day, m.hour, m.min, m.sec, m.year }),
        .iso => {
            const off = @abs(m.off);
            return w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2},{d:0>6}{s}{d:0>2}:{d:0>2} ", .{ @as(u64, @intCast(m.year)), m.month, m.day, m.hour, m.min, m.sec, m.nsec / 1000, if (m.off < 0) "-" else "+", off / 3600, off / 60 % 60 });
        },
        .stamp, .raw => try w.print("[{d: >5}.{d:0>6}", .{ r.time / 1000000, r.time % 1000000 }),
    }
    if (show_delta) try w.print(" <{d: >12.6}>", .{delta});
    try w.writeAll("] ");
}

/// The part before the first ": " is the driver or program that speaks.
fn colored(w: *std.Io.Writer, r: *const kmsg.Record, indent: usize) void {
    var s = r.text;
    const urgent: []const u8 = if (r.priority) |p| switch (p.level) {
        1 => "\x1b[7m\x1b[31m",
        2 => "\x1b[1m\x1b[31m",
        3 => "\x1b[31m",
        4 => "\x1b[1m",
        else => "",
    } else "";
    if (std.mem.indexOf(u8, s, ": ")) |k| {
        w.writeAll(paint.subsystem) catch {};
        text(w, s[0 .. k + 2], indent);
        w.writeAll(paint.off) catch {};
        s = s[k + 2 ..];
    }
    w.writeAll(urgent) catch {};
    text(w, s, indent);
    if (urgent.len > 0) w.writeAll(paint.off) catch {};
}

fn showJson(r: *const kmsg.Record) void {
    const o = core.out;
    o.write(if (count == 0) "\n      {\n" else "\n      },{\n");
    if (r.priority) |p| {
        if (decoded) {
            o.print("         \"fac\": \"{s}\",\n         \"pri\": \"{s}\",\n", .{ kmsg.facilities[p.facility], kmsg.levels[p.level] });
        } else o.print("         \"pri\": {d},\n", .{p.number()});
    }
    // A number that fills its column, as util-linux writes it.
    o.print("         \"time\": {d: >5}.{d:0>6},\n", .{ r.time / 1000000, r.time % 1000000 });
    if (r.caller) |c| {
        o.write("         \"caller\": ");
        quoted(c);
        o.write(",\n");
    }
    o.write("         \"msg\": ");
    quoted(r.text);
}

/// A JSON string. Bytes that are no UTF-8 become U+FFFD, as JSON has no others.
fn quoted(s: []const u8) void {
    std.json.Stringify.encodeJsonString(std.fmt.allocPrint(core.arena, "{f}", .{std.unicode.fmtUtf8(s)}) catch core.oom(), .{}, &core.out.w) catch {};
}
