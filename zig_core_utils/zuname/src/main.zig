//! zuname - print system information, as GNU uname does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zuname [OPTION]...
    \\Print certain system information. With no OPTION, same as -s.
    \\
    \\  -a, --all                print all information, in the following order,
    \\                             except omit -p and -i if unknown:
    \\  -s, --kernel-name        print the kernel name
    \\  -n, --nodename           print the network node hostname
    \\  -r, --kernel-release     print the kernel release
    \\  -v, --kernel-version     print the kernel version
    \\  -m, --machine            print the machine hardware name
    \\  -p, --processor          print the processor type (non-portable)
    \\  -i, --hardware-platform  print the hardware platform (non-portable)
    \\  -o, --operating-system   print the operating system
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zuname", help, run);
}

const O = enum { sysname, nodename, release, kernel_version, machine, processor, platform, system, all, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .s = 'a', .l = "all" },
    .{ .id = .sysname, .s = 's', .l = "kernel-name" },
    .{ .id = .nodename, .s = 'n', .l = "nodename" },
    .{ .id = .release, .s = 'r', .l = "kernel-release" },
    .{ .id = .kernel_version, .s = 'v', .l = "kernel-version" },
    .{ .id = .machine, .s = 'm', .l = "machine" },
    .{ .id = .processor, .s = 'p', .l = "processor" },
    .{ .id = .platform, .s = 'i', .l = "hardware-platform" },
    .{ .id = .system, .s = 'o', .l = "operating-system" },
    // Older names of the same things.
    .{ .id = .sysname, .l = "sysname" },
    .{ .id = .release, .l = "release" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    // In the order of printing, the first eight members of O.
    var want: [8]bool = @splat(false);
    var all = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .all => all = true,
        .help => core.help(),
        .version => core.version(),
        else => |f| want[@intFromEnum(f)] = true,
    };
    if (p.operands.items.len > 0) core.usageErr(1, "extra operand {f}", .{core.q(p.operands.items[0])});
    if (all) want = @splat(true);
    if (std.mem.allEqual(bool, &want, false)) want[0] = true;

    const u = core.sys.uname() catch |e| core.dieErr(1, e, "cannot get system name", .{});
    const mac = @import("builtin").os.tag == .macos;
    const text = [8]?[]const u8{
        u.sysname(),
        u.nodename(),
        u.release(),
        u.version(),
        u.machine(),
        // Linux does not tell these two; macOS has a name for the processor family.
        if (!mac) null else if (std.mem.startsWith(u8, u.machine(), "arm")) "arm" else "i386",
        null,
        if (std.mem.eql(u8, u.sysname(), "Linux")) "GNU/Linux" else u.sysname(),
    };
    var first = true;
    for (want, text) |w, t| {
        if (!w or (all and t == null)) continue;
        if (!first) core.out.byte(' ');
        first = false;
        core.out.write(t orelse "unknown");
    }
    core.out.byte('\n');
    return 0;
}
