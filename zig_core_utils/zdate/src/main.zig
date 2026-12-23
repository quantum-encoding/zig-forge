//! zdate - print or set the system date and time, as GNU date does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const time = core.time;

pub const std_options = core.std_options;

const help =
    \\Usage: zdate [OPTION]... [+FORMAT]
    \\  or:  zdate [-u|--utc|--universal] [MMDDhhmm[[CC]YY][.ss]]
    \\Display date and time in the given FORMAT.
    \\With -s, or with [MMDDhhmm[[CC]YY][.ss]], set the date and time.
    \\
    \\  -d, --date=STRING          display time described by STRING, not 'now'
    \\  -f, --file=DATEFILE        like --date; once for each line of DATEFILE
    \\  -I[FMT], --iso-8601[=FMT]  output date/time in ISO 8601 format.
    \\                               FMT is date, hours, minutes, seconds, or ns
    \\      --resolution           output the available resolution of timestamps
    \\  -R, --rfc-email            output date and time in RFC 5322 format
    \\      --rfc-3339=FMT         output date/time in RFC 3339 format.
    \\                               FMT is date, seconds, or ns
    \\  -r, --reference=FILE       display the last modification time of FILE
    \\  -s, --set=STRING           set time described by STRING
    \\  -u, --utc, --universal     print or set Coordinated Universal Time (UTC)
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
    \\FORMAT sequences are those of strftime with GNU's additions: %N nanoseconds,
    \\%s seconds since 1970, %q quarter, %:z +hh:mm, %::z +hh:mm:ss, and the flags
    \\- (no padding), _ (spaces), 0 (zeros), + (zeros, + before years over 4 digits),
    \\^ (upper case) and # (opposite case), each optionally followed by a width.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdate", help, run);
}

const O = enum { date, debug, file, iso, resolution, email, rfc3339, reference, set, utc, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .date, .s = 'd', .l = "date", .arg = .required },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .file, .s = 'f', .l = "file", .arg = .required },
    .{ .id = .iso, .s = 'I', .l = "iso-8601", .arg = .optional },
    .{ .id = .resolution, .l = "resolution" },
    .{ .id = .email, .s = 'R', .l = "rfc-email" },
    .{ .id = .email, .l = "rfc-822" },
    .{ .id = .email, .l = "rfc-2822" },
    .{ .id = .rfc3339, .l = "rfc-3339", .arg = .required },
    .{ .id = .reference, .s = 'r', .l = "reference", .arg = .required },
    .{ .id = .set, .s = 's', .l = "set", .arg = .required },
    .{ .id = .utc, .s = 'u', .l = "utc" },
    .{ .id = .utc, .l = "universal" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const default_format = "%a %b %e %H:%M:%S %Z %Y";

fn run(args: []const []const u8) u8 {
    var format: ?[]const u8 = null;
    var text: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var reference: ?[]const u8 = null;
    var set: ?[]const u8 = null;
    var resolution = false;
    var utc = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| {
        const new: ?[]const u8 = switch (o.id) {
            .iso => if (o.value) |v| core.opts.choice([]const u8, "--iso-8601", v, &.{
                .{ "hours", "%Y-%m-%dT%H%:z" },
                .{ "minutes", "%Y-%m-%dT%H:%M%:z" },
                .{ "date", "%Y-%m-%d" },
                .{ "seconds", "%Y-%m-%dT%H:%M:%S%:z" },
                .{ "ns", "%Y-%m-%dT%H:%M:%S,%N%:z" },
            }, 1) else "%Y-%m-%d",
            .rfc3339 => core.opts.choice([]const u8, "--rfc-3339", o.value.?, &.{
                .{ "date", "%Y-%m-%d" },
                .{ "seconds", "%Y-%m-%d %H:%M:%S%:z" },
                .{ "ns", "%Y-%m-%d %H:%M:%S.%N%:z" },
            }, 1),
            .email => "%a, %d %b %Y %H:%M:%S %z",
            else => null,
        };
        if (new) |f| {
            if (format != null) core.die(1, "multiple output formats specified", .{});
            format = f;
        }
        switch (o.id) {
            .date => text = o.value,
            .file => file = o.value,
            .reference => reference = o.value,
            .set => set = o.value,
            .resolution => resolution = true,
            .utc => utc = true,
            .help => core.help(),
            .version => core.version(),
            else => {},
        }
    }
    const sources = @as(u8, @intFromBool(text != null)) + @intFromBool(file != null) +
        @intFromBool(reference != null) + @intFromBool(resolution);
    if (sources > 1) core.usageErr(1, "the options to specify dates for printing are mutually exclusive", .{});
    if (set != null and sources > 0) core.usageErr(1, "the options to print and set the time may not be used together", .{});

    var digits: ?[]const u8 = null;
    const rest = p.operands.items;
    if (rest.len > 0) {
        if (rest.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(rest[1])});
        if (rest[0].len > 0 and rest[0][0] == '+') {
            if (format != null) core.die(1, "multiple output formats specified", .{});
            format = rest[0][1..];
        } else if (set != null or sources > 0) {
            core.usageErr(1, "the argument {f} lacks a leading '+';\nwhen using an option to specify date(s), any non-option\nargument must be a format string beginning with '+'", .{core.q(rest[0])});
        } else digits = rest[0];
    }
    const zone: time.Zone = if (utc) .utc else .local();
    const now = sys.now(.real);
    const f = format orelse if (resolution) "%s.%N" else default_format;

    if (file) |name| return each(name, f, zone, now);
    if (resolution) {
        show(f, .{ .nsec = 1 }, .utc);
        return 0;
    }
    if (reference) |r| {
        const st = sys.stat(r) catch |e| core.dieErr(1, e, "{f}", .{core.qf(r)});
        show(f, st.mtime, zone);
        return 0;
    }
    if (set orelse digits) |s| {
        const t = (if (set != null) core.date.parse(s, now, zone) else core.date.parseDigits(s, false, now, zone)) orelse
            core.die(1, "invalid date {f}", .{core.q(s)});
        var status: u8 = 0;
        sys.setClock(t) catch |e| {
            core.fail(e, "cannot set date", .{});
            status = 1;
        };
        show(f, t, zone);
        return status;
    }
    const t = if (text) |s| core.date.parse(s, now, zone) orelse
        core.die(1, "invalid date {f}", .{core.q(s)}) else now;
    show(f, t, zone);
    return 0;
}

fn show(f: []const u8, t: sys.Time, zone: time.Zone) void {
    if (!time.inRange(t.sec)) core.die(1, "time '{d}' is out of range", .{t.sec});
    time.strftime(core.out, f, zone.tm(t));
    core.out.byte('\n');
}

/// --file: one date for each line.
fn each(name: []const u8, f: []const u8, zone: time.Zone, now: sys.Time) u8 {
    const fd = if (std.mem.eql(u8, name, "-")) 0 else sys.open(name, .{}) catch |e|
        core.dieErr(1, e, "{f}", .{core.qf(name)});
    var lines: core.input.Lines = .init(fd, '\n');
    var status: u8 = 0;
    while (lines.next() catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)})) |l| {
        if (core.date.parse(l.text, now, zone)) |t| show(f, t, zone) else {
            core.warn("invalid date {f}", .{core.q(l.text)});
            status = 1;
        }
    }
    return status;
}
