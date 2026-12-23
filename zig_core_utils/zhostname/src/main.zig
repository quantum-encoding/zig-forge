//! zhostname - print or set the name of this host.

const std = @import("std");
const core = @import("core");
const host = core.digest.host;

pub const std_options = core.std_options;

const help =
    \\Usage: zhostname [-s|-f|-d|-i] [-F FILE | NAME]
    \\Print or set the system's host name.
    \\
    \\  -s, --short        print the name up to the first dot
    \\  -f, --fqdn, --long print the full name, with the domain, from /etc/hosts
    \\  -d, --domain       print the domain of the full name
    \\  -i, --ip-address   print the addresses that /etc/hosts gives the name
    \\  -F, --file=FILE    set the name to the first line of FILE that is no comment
    \\  -h, --help         display this help and exit
    \\  -V, --version      output version information and exit
    \\
    \\Only the superuser can set the name, and it lasts until the system restarts.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zhostname", help, run);
}

const O = enum { short, long, domain, address, file, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .short, .s = 's', .l = "short" },
    .{ .id = .long, .s = 'f', .l = "fqdn" },
    .{ .id = .long, .l = "long" },
    .{ .id = .domain, .s = 'd', .l = "domain" },
    .{ .id = .address, .s = 'i', .l = "ip-address" },
    .{ .id = .file, .s = 'F', .l = "file", .arg = .required },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var show: ?O = null;
    var file: ?[]const u8 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .file => file = o.value,
        .help => core.help(),
        .version => core.version(),
        else => |x| show = x,
    };
    const names = p.operands.items;
    if (names.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(names[1])});
    if (file) |f| return set(fromFile(f));
    if (names.len == 1) return set(names[0]);

    const u = core.sys.uname() catch |e| core.dieErr(1, e, "cannot get the host name", .{});
    const name = u.nodename();
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    switch (show orelse .file) {
        .short => core.out.print("{s}\n", .{name[0..dot]}),
        .address => {
            for (entries(name), 0..) |h, i| core.out.print("{s}{s}", .{ if (i > 0) " " else "", h.address });
            core.out.byte('\n');
        },
        .long => core.out.print("{s}\n", .{fullName(name)}),
        .domain => {
            const full = fullName(name);
            if (std.mem.indexOfScalar(u8, full, '.')) |k| core.out.print("{s}\n", .{full[k + 1 ..]});
        },
        else => core.out.print("{s}\n", .{name}),
    }
    return 0;
}

/// The official name, or the plain one when /etc/hosts does not list it.
fn fullName(name: []const u8) []const u8 {
    const h = host.hostLines(name);
    return if (h.len == 0) name else h[0].name;
}

fn entries(name: []const u8) []const host.HostLine {
    const h = host.hostLines(name);
    if (h.len == 0) core.die(1, "Name or service not known", .{});
    return h;
}

fn fromFile(path: []const u8) []const u8 {
    const text = core.input.readFile(path) catch |e| core.dieErr(1, e, "{f}", .{core.qf(path)});
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const s = std.mem.trim(u8, l, " \t\r");
        if (s.len > 0 and s[0] != '#') return s;
    }
    core.die(1, "{f}: no host name", .{core.qf(path)});
}

fn set(name: []const u8) u8 {
    if (!valid(name)) core.die(1, "the specified hostname is invalid", .{});
    host.setHostname(name) catch |e| switch (e) {
        error.EPERM => core.die(1, "you must be root to change the host name", .{}),
        error.EINVAL => core.die(1, "name too long", .{}),
        else => core.dieErr(1, e, "sethostname", .{}),
    };
    return 0;
}

/// Letters, digits, dots and inner hyphens.
fn valid(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0]) or !std.ascii.isAlphanumeric(name[name.len - 1])) return false;
    for (name, 0..) |c, i| {
        if (c == '.') {
            if (!std.ascii.isAlphanumeric(name[i - 1])) return false;
        } else if (c == '-') {
            if (name[i - 1] == '.') return false;
        } else if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}
