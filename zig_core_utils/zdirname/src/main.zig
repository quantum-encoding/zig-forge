//! zdirname - strip the last component from file names, as GNU dirname does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zdirname [OPTION] NAME...
    \\Output each NAME with its last non-slash component and trailing slashes
    \\removed; if NAME contains no /'s, output '.' (meaning the current directory).
    \\
    \\  -z, --zero        end each output line with NUL, not newline
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Examples:
    \\  zdirname /usr/bin/          -> "/usr"
    \\  zdirname dir1/str dir2/str  -> "dir1" followed by "dir2"
    \\  zdirname stdio.h            -> "."
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdirname", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { zero, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var end: u8 = '\n';
    while (p.next()) |x| switch (x.id) {
        .zero => end = 0,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    for (p.operands.items) |n| {
        core.out.write(core.fs.dirName(n));
        core.out.byte(end);
    }
    return 0;
}
