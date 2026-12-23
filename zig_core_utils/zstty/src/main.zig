//! zstty - print and change terminal settings, as GNU stty does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const host = core.digest.host;
const out = core.out;
const linux = sys.is_linux;

pub const std_options = core.std_options;

const help =
    \\Usage: zstty [-F DEVICE | --file=DEVICE] [SETTING]...
    \\  or:  zstty [-F DEVICE | --file=DEVICE] [-a|--all]
    \\  or:  zstty [-F DEVICE | --file=DEVICE] [-g|--save]
    \\Print or change terminal characteristics.
    \\
    \\  -a, --all          print all current settings in human-readable form
    \\  -g, --save         print all current settings in a stty-readable form
    \\  -F, --file=DEVICE  open and use the specified DEVICE instead of stdin
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
    \\A - before SETTING turns it off, where that makes sense.
    \\
    \\Special characters, each followed by CHAR:
    \\  discard eof eol eol2 erase intr kill lnext quit rprnt start stop susp swtch
    \\  werase
    \\CHAR is taken literally, or coded as in ^c, 0x37, 0177 or 127; ^- or undef
    \\turns the character off.
    \\
    \\Special settings:
    \\  N            set the input and output speeds to N bauds
    \\  cols N       tell the kernel that the terminal has N columns; also columns N
    \\  rows N       tell the kernel that the terminal has N rows
    \\  [-]drain     wait for transmission before applying settings (on by default)
    \\  ispeed N     set the input speed to N
    \\  ospeed N     set the output speed to N
    \\  line N       use line discipline N
    \\  min N        with -icanon, set N characters minimum for a completed read
    \\  time N       with -icanon, set read timeout of N tenths of a second
    \\  size         print the number of rows and columns according to the kernel
    \\  speed        print the terminal speed
    \\
    \\Control settings: clocal cread crtscts csN (N in 5..8) cstopb hup hupcl parenb
    \\  parodd cmspar
    \\Input settings: brkint icrnl ignbrk igncr ignpar imaxbel inlcr inpck istrip
    \\  iutf8 iuclc ixany ixoff ixon parmrk tandem
    \\Output settings: bsN crN ffN nlN tabN vtN ocrnl ofdel ofill olcuc onlcr onlret
    \\  onocr opost
    \\Local settings: crterase crtkill ctlecho echo echoctl echoe echok echoke echonl
    \\  echoprt extproc flusho icanon iexten isig noflsh prterase tostop xcase
    \\Combinations: cbreak cooked crt dec decctlq ek evenp lcase litout nl oddp parity
    \\  pass8 raw sane tabs
    \\
    \\Handle the tty line connected to standard input. Without arguments, print baud
    \\rate, line discipline, and deviations from stty sane.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zstty", help, run);
}

// ── What there is to set ────────────────────────────────────────────────────

const Field = enum { control, input, output, local, combination };

const How = packed struct {
    /// stty sane turns it on, or off.
    on: bool = false,
    off: bool = false,
    /// May be negated with "-".
    rev: bool = true,
    /// Another name of a setting that is listed already.
    omit: bool = false,
};

const Mode = struct {
    name: []const u8,
    field: Field,
    how: How,
    bits: u64 = 0,
    /// The bits that the value takes up, if more than `bits`.
    mask: u64 = 0,
};

/// A flag: its value on Linux and on macOS, 0 where the system lacks it.
fn flag(name: []const u8, field: Field, how: How, l: u64, d: u64) Mode {
    return .{ .name = name, .field = field, .how = how, .bits = if (linux) l else d };
}

/// One of several values of a group of bits.
fn value(name: []const u8, field: Field, how: How, l: [2]u64, d: [2]u64) Mode {
    const v = if (linux) l else d;
    return .{ .name = name, .field = field, .how = how, .bits = v[0], .mask = v[1] };
}

const sane: How = .{ .on = true };
const insane: How = .{ .off = true };
const free: How = .{};
const again: How = .{ .omit = true };
const fixed: How = .{ .rev = false };
const sane_value: How = .{ .on = true, .rev = false };
const insane_value: How = .{ .off = true, .rev = false };

const all_modes = [_]Mode{
    flag("parenb", .control, free, 0o400, 0x1000),
    flag("parodd", .control, free, 0o1000, 0x2000),
    flag("cmspar", .control, free, 0o10000000000, 0),
    value("cs5", .control, fixed, .{ 0, 0o60 }, .{ 0, 0x300 }),
    value("cs6", .control, fixed, .{ 0o20, 0o60 }, .{ 0x100, 0x300 }),
    value("cs7", .control, fixed, .{ 0o40, 0o60 }, .{ 0x200, 0x300 }),
    value("cs8", .control, fixed, .{ 0o60, 0o60 }, .{ 0x300, 0x300 }),
    flag("hupcl", .control, free, 0o2000, 0x4000),
    flag("hup", .control, again, 0o2000, 0x4000),
    flag("cstopb", .control, free, 0o100, 0x400),
    flag("cread", .control, sane, 0o200, 0x800),
    flag("clocal", .control, free, 0o4000, 0x8000),
    flag("crtscts", .control, free, 0o20000000000, 0x30000),

    flag("ignbrk", .input, insane, 0o1, 0x1),
    flag("brkint", .input, sane, 0o2, 0x2),
    flag("ignpar", .input, free, 0o4, 0x4),
    flag("parmrk", .input, free, 0o10, 0x8),
    flag("inpck", .input, free, 0o20, 0x10),
    flag("istrip", .input, free, 0o40, 0x20),
    flag("inlcr", .input, insane, 0o100, 0x40),
    flag("igncr", .input, insane, 0o200, 0x80),
    flag("icrnl", .input, sane, 0o400, 0x100),
    flag("ixon", .input, free, 0o2000, 0x200),
    flag("ixoff", .input, insane, 0o10000, 0x400),
    flag("tandem", .input, again, 0o10000, 0x400),
    flag("iuclc", .input, insane, 0o1000, 0),
    flag("ixany", .input, insane, 0o4000, 0x800),
    flag("imaxbel", .input, sane, 0o20000, 0x2000),
    flag("iutf8", .input, insane, 0o40000, 0x4000),

    flag("opost", .output, sane, 0o1, 0x1),
    flag("olcuc", .output, insane, 0o2, 0),
    flag("ocrnl", .output, insane, 0o10, 0x10),
    flag("onlcr", .output, sane, 0o4, 0x2),
    flag("onocr", .output, insane, 0o20, 0x20),
    flag("onlret", .output, insane, 0o40, 0x40),
    flag("ofill", .output, insane, 0o100, 0x80),
    flag("ofdel", .output, insane, 0o200, 0x20000),
    value("nl1", .output, insane_value, .{ 0o400, 0o400 }, .{ 0x100, 0x300 }),
    value("nl0", .output, sane_value, .{ 0, 0o400 }, .{ 0, 0x300 }),
    value("cr3", .output, insane_value, .{ 0o3000, 0o3000 }, .{ 0x3000, 0x3000 }),
    value("cr2", .output, insane_value, .{ 0o2000, 0o3000 }, .{ 0x2000, 0x3000 }),
    value("cr1", .output, insane_value, .{ 0o1000, 0o3000 }, .{ 0x1000, 0x3000 }),
    value("cr0", .output, sane_value, .{ 0, 0o3000 }, .{ 0, 0x3000 }),
    value("tab3", .output, insane_value, .{ 0o14000, 0o14000 }, .{ 0x4, 0xc04 }),
    value("tab2", .output, insane_value, .{ 0o10000, 0o14000 }, .{ 0x800, 0xc04 }),
    value("tab1", .output, insane_value, .{ 0o4000, 0o14000 }, .{ 0x400, 0xc04 }),
    value("tab0", .output, sane_value, .{ 0, 0o14000 }, .{ 0, 0xc04 }),
    value("bs1", .output, insane_value, .{ 0o20000, 0o20000 }, .{ 0x8000, 0x8000 }),
    value("bs0", .output, sane_value, .{ 0, 0o20000 }, .{ 0, 0x8000 }),
    value("vt1", .output, insane_value, .{ 0o40000, 0o40000 }, .{ 0x10000, 0x10000 }),
    value("vt0", .output, sane_value, .{ 0, 0o40000 }, .{ 0, 0x10000 }),
    value("ff1", .output, insane_value, .{ 0o100000, 0o100000 }, .{ 0x4000, 0x4000 }),
    value("ff0", .output, sane_value, .{ 0, 0o100000 }, .{ 0, 0x4000 }),

    flag("isig", .local, sane, 0o1, 0x80),
    flag("icanon", .local, sane, 0o2, 0x100),
    flag("iexten", .local, sane, 0o100000, 0x400),
    flag("echo", .local, sane, 0o10, 0x8),
    flag("echoe", .local, sane, 0o20, 0x2),
    flag("crterase", .local, again, 0o20, 0x2),
    flag("echok", .local, sane, 0o40, 0x4),
    flag("echonl", .local, insane, 0o100, 0x10),
    flag("noflsh", .local, insane, 0o200, 0x80000000),
    flag("xcase", .local, insane, 0o4, 0),
    flag("tostop", .local, insane, 0o400, 0x400000),
    flag("echoprt", .local, insane, 0o2000, 0x20),
    flag("prterase", .local, again, 0o2000, 0x20),
    flag("echoctl", .local, sane, 0o1000, 0x40),
    flag("ctlecho", .local, again, 0o1000, 0x40),
    flag("echoke", .local, sane, 0o4000, 0x1),
    flag("crtkill", .local, again, 0o4000, 0x1),
    flag("flusho", .local, insane, 0o10000, 0x800000),
    flag("extproc", .local, insane, 0o200000, 0x800),
};

const Flags = if (linux) u32 else u64;
const icanon: Flags = if (linux) 0o2 else 0x100;

/// Combinations, and whether they may be negated.
const combinations = [_]struct { []const u8, bool }{
    .{ "evenp", true },  .{ "parity", true }, .{ "oddp", true },  .{ "nl", true },     .{ "ek", false },    .{ "sane", false },
    .{ "cooked", true }, .{ "raw", true },    .{ "pass8", true }, .{ "litout", true }, .{ "cbreak", true }, .{ "decctlq", true },
    .{ "tabs", true },   .{ "lcase", true },  .{ "LCASE", true }, .{ "crt", false },   .{ "dec", false },
};

const Char = struct { name: []const u8, usual: u8, at: u8 };

/// "Off" for a special character.
const undef: u8 = if (linux) 0 else 0xff;

fn char(name: []const u8, usual: u8, l: ?u8, d: ?u8) ?Char {
    return .{ .name = name, .usual = usual, .at = (if (linux) l else d) orelse return null };
}

const at_min: u8 = if (linux) 6 else 16;
const at_time: u8 = if (linux) 5 else 17;

const maybe_chars = [_]?Char{
    char("intr", 3, 0, 8),      char("quit", 0o34, 1, 9),    char("erase", 0o177, 2, 3),  char("kill", 0o25, 3, 5),
    char("eof", 4, 4, 0),       char("eol", undef, 11, 1),   char("eol2", undef, 16, 2),  char("swtch", undef, 7, null),
    char("start", 0o21, 8, 12), char("stop", 0o23, 9, 13),   char("susp", 0o32, 10, 10),  char("dsusp", 0o31, null, 11),
    char("rprnt", 0o22, 12, 6), char("werase", 0o27, 14, 4), char("lnext", 0o26, 15, 14), char("discard", 0o17, 13, 15),
};

const chars = blk: {
    var n = 0;
    for (maybe_chars) |c| n += @intFromBool(c != null);
    var r: [n]Char = undefined;
    n = 0;
    for (maybe_chars) |c| if (c) |x| {
        r[n] = x;
        n += 1;
    };
    break :blk r;
};

// ── Speeds ──────────────────────────────────────────────────────────────────

/// Linux codes speeds in five bits of the control flags.
const speed_mask = 0o10017;
const speeds = [_]u32{ 0, 50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 9600, 19200, 38400 };
const more_speeds = [_]u32{
    57600, 115200, 230400, 460800, 500000, 576000, 921600, 1000000, 1152000, 1500000, 2000000, 2500000, 3000000, 3500000, 4000000,
};

fn speedOf(t: *const host.Terminal) struct { in: u64, out: u64 } {
    if (!linux) return .{ .in = t.ispeed, .out = t.ospeed };
    const c = t.control & speed_mask;
    const v: u64 = if (c < 16) speeds[c] else if (c > 0o10000 and c - 0o10001 < more_speeds.len) more_speeds[c - 0o10001] else 0;
    return .{ .in = v, .out = v };
}

fn parseSpeed(s: []const u8) ?u32 {
    if (std.mem.eql(u8, s, "exta")) return 19200;
    if (std.mem.eql(u8, s, "extb")) return 38400;
    if (std.mem.eql(u8, s, "134.5")) return 134;
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    if (!std.ascii.isDigit(s[0])) return null;
    for (speeds) |x| if (x == n) return n;
    for (more_speeds) |x| if (x == n and (linux or n <= 230400)) return n;
    return null;
}

fn setSpeed(t: *host.Terminal, n: u32, in: bool, o: bool) void {
    if (!linux) {
        if (in) t.ispeed = n;
        if (o) t.ospeed = n;
        return;
    }
    // One field serves both directions here, and a zero input speed means "the same".
    if (in and !o and n == 0) return;
    const code: u32 = for (speeds, 0..) |x, i| {
        if (x == n) break @intCast(i);
    } else for (more_speeds, 0..) |x, i| {
        if (x == n) break @intCast(0o10001 + i);
    } else unreachable;
    t.control = t.control & ~@as(u32, speed_mask) | code;
}

// ── Command line ────────────────────────────────────────────────────────────

var device: []const u8 = "standard input";

fn run(args: []const []const u8) u8 {
    var all = false;
    var save = false;
    var file: ?[]const u8 = null;
    var settings: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    // Settings may look like options ("-echo"), so only these count as such.
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const long = a.len > 2 and std.mem.startsWith(u8, a, "--");
        if (std.mem.eql(u8, a, "-a") or long and std.mem.startsWith(u8, "--all", a)) {
            all = true;
        } else if (std.mem.eql(u8, a, "-g") or long and std.mem.startsWith(u8, "--save", a)) {
            save = true;
        } else if (std.mem.eql(u8, a, "-ag") or std.mem.eql(u8, a, "-ga")) {
            all = true;
            save = true;
        } else if (long and std.mem.startsWith(u8, "--help", a)) {
            core.help();
        } else if (long and std.mem.startsWith(u8, "--version", a)) {
            core.version();
        } else if (std.mem.startsWith(u8, a, "-F") or std.mem.startsWith(u8, a, "--file")) {
            if (file != null) core.die(1, "only one device may be specified", .{});
            const eq = std.mem.indexOfScalar(u8, a, '=');
            if (a[1] == 'F' and a.len > 2) {
                file = a[2..];
            } else if (a[1] == '-' and eq != null) {
                file = a[eq.? + 1 ..];
            } else {
                i += 1;
                if (i == args.len) invalid(a);
                file = args[i];
            }
        } else settings.append(core.arena, a) catch core.oom();
    }
    if (all and save) core.die(1, "the options for verbose and stty-readable output styles are\nmutually exclusive", .{});
    if ((all or save) and settings.items.len > 0) core.die(1, "when specifying an output style, modes may not be set", .{});

    var fd: sys.fd_t = 0;
    if (file) |f| {
        device = f;
        // Without this a line that waits for a carrier would hold us up.
        fd = sys.open(f, .{ .nonblock = true, .noctty = true }) catch |e| core.dieErr(1, e, "{f}", .{core.qf(f)});
    }
    // Everything is tried on a copy first, so that a mistake at the end of the line
    // cannot leave the terminal half changed.
    var trial: host.Terminal = .{};
    var check: Apply = .{ .t = &trial, .fd = fd, .checking = true };
    check.all(settings.items);

    var t = host.getTerminal(fd) catch |e| core.dieErr(1, e, "{f}", .{core.qf(device)});
    columns = if (sys.winsize(1)) |s| (if (s.cols > 0) s.cols else 80) else envColumns();
    if (settings.items.len == 0) {
        if (save) saved(&t) else if (all) everything(&t, fd) else changed(&t);
        return 0;
    }
    var real: Apply = .{ .t = &t, .fd = fd, .checking = false };
    real.all(settings.items);
    if (!real.modified) return 0;
    host.setTerminal(fd, &t, real.drain) catch |e| core.dieErr(1, e, "{f}", .{core.qf(device)});
    // The call succeeds if only some of it could be done.
    const now = host.getTerminal(fd) catch |e| core.dieErr(1, e, "{f}", .{core.qf(device)});
    if (!same(&now, &t)) core.die(1, "{f}: unable to perform all requested operations", .{core.qf(device)});
    return 0;
}

fn same(a: *const host.Terminal, b: *const host.Terminal) bool {
    if (a.input != b.input or a.output != b.output or a.control != b.control or a.local != b.local) return false;
    if (linux and a.line != b.line) return false;
    if (!linux and (a.ispeed != b.ispeed or a.ospeed != b.ospeed)) return false;
    return std.mem.eql(u8, &a.cc, &b.cc);
}

fn envColumns() u16 {
    return std.fmt.parseInt(u16, core.getenv("COLUMNS") orelse return 80, 10) catch 80;
}

// ── Changing ────────────────────────────────────────────────────────────────

const Apply = struct {
    t: *host.Terminal,
    fd: sys.fd_t,
    checking: bool,
    modified: bool = false,
    drain: bool = true,
    args: []const []const u8 = &.{},
    i: usize = 0,

    fn all(x: *Apply, args: []const []const u8) void {
        x.args = args;
        while (x.i < args.len) : (x.i += 1) x.one(args[x.i]);
    }

    fn next(x: *Apply) []const u8 {
        const a = x.args[x.i];
        x.i += 1;
        if (x.i == x.args.len) core.usageErr(1, "missing argument to {f}", .{core.q(a)});
        return x.args[x.i];
    }

    fn number(x: *Apply, max: u64) u64 {
        const s = x.next();
        // Decimal, octal with 0 or hexadecimal with 0x.
        const base: u8 = if (s.len > 2 and s[0] == '0' and (s[1] | 32) == 'x') 16 else if (s.len > 1 and s[0] == '0') 8 else 10;
        const digits = if (base == 16) s[2..] else s;
        const bad = digits.len == 0 or !std.ascii.isHex(digits[0]);
        const n = if (bad) null else std.fmt.parseInt(u64, digits, base) catch null;
        if (n == null) core.die(1, "invalid integer argument: {f}", .{core.q(s)});
        if (n.? > max) core.die(1, "invalid integer argument: {f}: Value too large for defined data type", .{core.q(s)});
        return n.?;
    }

    fn one(x: *Apply, a: []const u8) void {
        const off = a.len > 0 and a[0] == '-';
        const name = if (off) a[1..] else a;
        const eq = std.mem.eql;
        if (eq(u8, name, "drain")) {
            x.drain = !off;
            return;
        }
        for (all_modes) |m| if (eq(u8, m.name, name)) {
            if (m.bits == 0 and m.mask == 0) break;
            if (off and !m.how.rev) break;
            return x.mode(m, !off);
        };
        for (combinations) |c| if (eq(u8, c[0], name)) {
            if (off and !c[1]) break;
            x.combine(name, off);
            x.modified = true;
            return;
        };
        if (off) invalid(a);
        for (chars) |c| if (eq(u8, c.name, name)) {
            x.t.cc[c.at] = x.character(x.next());
            x.modified = true;
            return;
        };
        if (eq(u8, a, "min") or eq(u8, a, "time")) {
            x.t.cc[if (a[0] == 'm') at_min else at_time] = @intCast(x.number(255));
            x.modified = true;
        } else if (eq(u8, a, "ispeed") or eq(u8, a, "ospeed")) {
            const s = x.next();
            const n = parseSpeed(s) orelse core.usageErr(1, "invalid {s} {f}", .{ a, core.q(s) });
            setSpeed(x.t, n, a[0] == 'i', a[0] == 'o');
            x.modified = true;
        } else if (eq(u8, a, "rows") or eq(u8, a, "cols") or eq(u8, a, "columns")) {
            const n: u16 = @intCast(x.number(65535));
            if (x.checking) return;
            var s = sys.winsize(x.fd) orelse sys.Size{ .cols = 0, .rows = 0 };
            if (a[0] == 'r') s.rows = n else s.cols = n;
            host.setWindowSize(x.fd, s) catch |e| core.dieErr(1, e, "{f}", .{core.qf(device)});
        } else if (eq(u8, a, "size")) {
            if (x.checking) return;
            const s = sys.winsize(x.fd) orelse core.die(1, "{f}: no size information for this device", .{core.qf(device)});
            out.print("{d} {d}\n", .{ s.rows, s.cols });
        } else if (linux and eq(u8, a, "line")) {
            const n: u8 = @intCast(x.number(255));
            if (linux) x.t.line = n;
            x.modified = true;
        } else if (eq(u8, a, "speed")) {
            if (x.checking) return;
            const s = speedOf(x.t);
            if (s.in == 0 or s.in == s.out) out.print("{d}\n", .{s.out}) else out.print("{d} {d}\n", .{ s.in, s.out });
        } else if (parseSpeed(a)) |n| {
            setSpeed(x.t, n, true, true);
            x.modified = true;
        } else if (recover(x.t, a)) {
            x.modified = true;
        } else invalid(a);
    }

    fn mode(x: *Apply, m: Mode, on: bool) void {
        const f = switch (m.field) {
            .control => &x.t.control,
            .input => &x.t.input,
            .output => &x.t.output,
            .local => &x.t.local,
            .combination => unreachable,
        };
        const bits: Flags = @intCast(m.bits);
        const mask: Flags = @intCast(m.mask);
        f.* = f.* & ~mask & ~bits | if (on) bits else 0;
        x.modified = true;
    }

    fn set(x: *Apply, comptime names: []const u8) void {
        comptime var it = std.mem.tokenizeScalar(u8, names, ' ');
        inline while (comptime it.next()) |n| {
            const off = n[0] == '-';
            const m = comptime for (all_modes) |m| {
                if (std.mem.eql(u8, m.name, if (off) n[1..] else n)) break m;
            } else @compileError("no mode " ++ n);
            if (m.bits != 0 or m.mask != 0) x.mode(m, !off);
        }
    }

    fn reset(x: *Apply, comptime name: []const u8) void {
        for (chars) |c| if (std.mem.eql(u8, c.name, name)) {
            x.t.cc[c.at] = c.usual;
        };
    }

    fn combine(x: *Apply, name: []const u8, off: bool) void {
        const eq = std.mem.eql;
        if (eq(u8, name, "evenp") or eq(u8, name, "parity")) {
            if (off) x.set("-parenb cs8") else x.set("parenb -parodd cs7");
        } else if (eq(u8, name, "oddp")) {
            if (off) x.set("-parenb cs8") else x.set("parenb parodd cs7");
        } else if (eq(u8, name, "nl")) {
            if (off) x.set("icrnl -inlcr -igncr onlcr -ocrnl -onlret") else x.set("-icrnl -onlcr");
        } else if (eq(u8, name, "ek")) {
            x.reset("erase");
            x.reset("kill");
        } else if (eq(u8, name, "sane")) {
            for (chars) |c| x.t.cc[c.at] = c.usual;
            for (all_modes) |m| {
                if (m.bits == 0 and m.mask == 0) continue;
                if (m.how.on) x.mode(m, true) else if (m.how.off and m.mask == 0) x.mode(m, false);
            }
            // On these systems the places of min and time are their own.
            x.t.cc[at_min] = 1;
            x.t.cc[at_time] = 0;
        } else if (eq(u8, name, "cbreak")) {
            if (off) x.set("icanon") else x.set("-icanon");
        } else if (eq(u8, name, "pass8")) {
            if (off) x.set("parenb cs7 istrip") else x.set("-parenb cs8 -istrip");
        } else if (eq(u8, name, "litout")) {
            if (off) x.set("parenb cs7 istrip opost") else x.set("-parenb cs8 -istrip -opost");
        } else if (eq(u8, name, "raw") or eq(u8, name, "cooked")) {
            if ((name[0] == 'r') == off) {
                x.set("brkint ignpar istrip icrnl ixon opost isig icanon");
            } else {
                // No processing of input at all, so every bit of it.
                x.t.input = 0;
                x.set("-opost -isig -icanon -xcase");
                x.t.cc[at_min] = 1;
                x.t.cc[at_time] = 0;
            }
        } else if (eq(u8, name, "decctlq")) {
            if (off) x.set("ixany") else x.set("-ixany");
        } else if (eq(u8, name, "tabs")) {
            if (off) x.set("tab3") else x.set("tab0");
        } else if (std.ascii.eqlIgnoreCase(name, "lcase")) {
            if (off) x.set("-xcase -iuclc -olcuc") else x.set("xcase iuclc olcuc");
        } else if (eq(u8, name, "crt")) {
            x.set("echoe echoctl echoke");
        } else if (eq(u8, name, "dec")) {
            for (chars) |c| {
                if (eq(u8, c.name, "intr")) x.t.cc[c.at] = 3;
                if (eq(u8, c.name, "erase")) x.t.cc[c.at] = 127;
                if (eq(u8, c.name, "kill")) x.t.cc[c.at] = 21;
            }
            x.set("echoe echoctl echoke -ixany");
        } else unreachable;
    }

    fn character(x: *Apply, s: []const u8) u8 {
        if (s.len == 1) return s[0];
        if (s.len == 0 or std.mem.eql(u8, s, "^-") or std.mem.eql(u8, s, "undef")) return undef;
        if (s[0] == '^') return if (s[1] == '?') 127 else s[1] & ~@as(u8, 0o140);
        x.i -= 1;
        return @intCast(x.number(255));
    }
};

fn invalid(a: []const u8) noreturn {
    core.usageErr(1, "invalid argument {f}", .{core.q(a)});
}

/// How many characters --save writes; the C library's structure has more of them
/// than Linux itself.
const saved_chars = if (linux) 32 else 20;

/// Undo `saved`. False, with nothing changed, if the text is something else.
fn recover(t: *host.Terminal, s: []const u8) bool {
    var n = t.*;
    var it = std.mem.splitScalar(u8, s, ':');
    inline for (.{ "input", "output", "control", "local" }) |f| {
        const x = it.next() orelse return false;
        if (x.len == 0 or !std.ascii.isHex(x[0])) return false;
        @field(n, f) = std.fmt.parseInt(Flags, x, 16) catch return false;
    }
    for (0..saved_chars) |i| {
        const x = it.next() orelse return false;
        if (x.len == 0 or !std.ascii.isHex(x[0])) return false;
        const c = std.fmt.parseInt(u8, x, 16) catch return false;
        if (i < n.cc.len) n.cc[i] = c;
    }
    if (it.next() != null) return false;
    t.* = n;
    return true;
}

// ── Showing ─────────────────────────────────────────────────────────────────

var columns: u16 = 80;
var column: usize = 0;

/// Print a word, on a new line if the present one is too short for it.
fn word(comptime fmt: []const u8, args: anytype) void {
    var b: [128]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch unreachable;
    if (column > 0) {
        if (columns < column + 1 + s.len) end() else {
            out.byte(' ');
            column += 1;
        }
    }
    out.write(s);
    column += s.len;
}

fn end() void {
    out.byte('\n');
    column = 0;
}

fn speedWords(t: *const host.Terminal) void {
    const s = speedOf(t);
    if (s.in == 0 or s.in == s.out) word("speed {d} baud;", .{s.out}) else word("ispeed {d} baud; ospeed {d} baud;", .{ s.in, s.out });
}

fn saved(t: *const host.Terminal) void {
    out.print("{x}:{x}:{x}:{x}", .{ t.input, t.output, t.control, t.local });
    for (0..saved_chars) |i| out.print(":{x}", .{if (i < t.cc.len) t.cc[i] else 0});
    out.byte('\n');
}

fn visible(b: *[8]u8, c: u8) []const u8 {
    if (c == undef) return "<undef>";
    var n: usize = 0;
    var x = c;
    if (x >= 128) {
        @memcpy(b[0..2], "M-");
        n = 2;
        x -= 128;
    }
    if (x < 32 or x == 127) {
        b[n] = '^';
        n += 1;
        x ^= 64;
    }
    b[n] = x;
    return b[0 .. n + 1];
}

fn everything(t: *const host.Terminal, fd: sys.fd_t) void {
    speedWords(t);
    if (sys.winsize(fd)) |s| {
        word("rows {d};", .{s.rows});
        word("columns {d};", .{s.cols});
    }
    if (linux) word("line = {d};", .{t.line});
    end();
    var b: [8]u8 = undefined;
    for (chars) |c| word("{s} = {s};", .{ c.name, visible(&b, t.cc[c.at]) });
    word("min = {d}; time = {d};", .{ t.cc[at_min], t.cc[at_time] });
    end();
    var field: Field = .control;
    for (all_modes) |m| {
        if (m.how.omit or (m.bits == 0 and m.mask == 0)) continue;
        if (m.field != field) end();
        field = m.field;
        if (isOn(t, m)) word("{s}", .{m.name}) else if (m.how.rev) word("-{s}", .{m.name});
    }
    end();
}

fn isOn(t: *const host.Terminal, m: Mode) bool {
    const f = switch (m.field) {
        .control => t.control,
        .input => t.input,
        .output => t.output,
        .local => t.local,
        .combination => unreachable,
    };
    return f & (if (m.mask != 0) m.mask else m.bits) == m.bits;
}

fn changed(t: *const host.Terminal) void {
    speedWords(t);
    if (linux) word("line = {d};", .{t.line});
    end();
    var b: [8]u8 = undefined;
    for (chars) |c| {
        if (t.cc[c.at] != c.usual) word("{s} = {s};", .{ c.name, visible(&b, t.cc[c.at]) });
    }
    if (t.local & icanon == 0) word("min = {d}; time = {d};", .{ t.cc[at_min], t.cc[at_time] });
    if (column > 0) end();
    var field: Field = .control;
    for (all_modes) |m| {
        if (m.how.omit or (m.bits == 0 and m.mask == 0)) continue;
        if (m.field != field and column > 0) end();
        field = m.field;
        if (isOn(t, m)) {
            if (m.how.off) word("{s}", .{m.name});
        } else if (m.how.on and m.how.rev) word("-{s}", .{m.name});
    }
    if (column > 0) end();
}
