//! zmknod - make device files and named pipes, as GNU mknod does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zmknod [OPTION]... NAME TYPE [MAJOR MINOR]
    \\Create the special file NAME of the given TYPE.
    \\
    \\  -m, --mode=MODE   set file permission bits to MODE, not a=rw - umask
    \\  -Z                accepted; there are no security contexts to set
    \\      --context[=CTX]  likewise
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Both MAJOR and MINOR must be specified when TYPE is b, c, or u, and they
    \\must be omitted when TYPE is p.  If MAJOR or MINOR begins with 0x or 0X,
    \\it is interpreted as hexadecimal; otherwise, if it begins with 0, as octal;
    \\otherwise, as decimal.  TYPE may be:
    \\
    \\  b      create a block (buffered) special file
    \\  c, u   create a character (unbuffered) special file
    \\  p      create a FIFO
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmknod", help, run);
}

/// A number in C's notation: 0x for hexadecimal, a leading 0 for octal.
fn number(s: []const u8, comptime what: []const u8) u32 {
    const hex = std.ascii.startsWithIgnoreCase(s, "0x");
    const base: u8 = if (hex) 16 else if (s.len > 1 and s[0] == '0') 8 else 10;
    const d = if (hex) s[2..] else s;
    const plain = for (d) |c| {
        if (!std.ascii.isHex(c)) break false;
    } else true;
    const n = if (plain) std.fmt.parseInt(u32, d, base) catch null else null;
    return n orelse core.die(1, "invalid " ++ what ++ " device number {f}", .{core.q(s)});
}

fn run(args: []const []const u8) u8 {
    const O = enum { mode, context, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .context, .s = 'Z' },
        .{ .id = .context, .l = "context", .arg = .optional },
        .{ .id = .mode, .s = 'm', .l = "mode", .arg = .required },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var text: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .mode => text = x.value,
        .context => core.fs.context(x.value),
        .help => core.help(),
        .version => core.version(),
    };
    const mode = core.fs.nodeMode(text);
    const a = p.operands.items;
    const fifo = a.len == 0 or (a.len > 1 and a[1].len > 0 and a[1][0] == 'p');
    const want: usize = if (fifo) 2 else 4;
    if (a.len < want) {
        if (a.len == 0) core.warn("missing operand", .{}) else core.warn("missing operand after {f}", .{core.q(a[a.len - 1])});
        if (want == 4 and a.len == 2) core.errOut().write("Special files require major and minor device numbers.\n");
        core.usage(1);
    }
    if (a.len > want) {
        core.warn("extra operand {f}", .{core.q(a[want])});
        if (want == 2 and a.len == 4) core.errOut().write("Fifos do not have major and minor device numbers.\n");
        core.usage(1);
    }
    const kind: u32 = if (a[1].len == 0) 0 else switch (a[1][0]) {
        'b' => sys.S.IFBLK,
        'c', 'u' => sys.S.IFCHR,
        'p' => sys.S.IFIFO,
        else => 0,
    };
    if (kind == 0) core.usageErr(1, "invalid device type {f}", .{core.q(a[1])});
    var major: u32 = 0;
    var minor: u32 = 0;
    if (!fifo) {
        major = number(a[2], "major");
        minor = number(a[3], "minor");
        // All bits set is the number that stands for no device.
        const none = if (sys.is_linux) major & minor == std.math.maxInt(u32) else major == 0xff and minor == 0xffffff;
        if (none) core.die(1, "invalid device {s} {s}", .{ a[2], a[3] });
    }
    sys.mknodAt(sys.cwd, a[0], kind | (mode orelse 0o666), major, minor) catch |e| core.dieErr(1, e, "{f}", .{core.qf(a[0])});
    if (mode) |m| sys.chmodNoFollowAt(sys.cwd, a[0], m) catch |e|
        core.dieErr(1, e, "cannot set permissions of {f}", .{core.qa(a[0])});
    return 0;
}
