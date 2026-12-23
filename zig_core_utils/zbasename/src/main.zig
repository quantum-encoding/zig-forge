//! zbasename - strip directory and suffix from file names, as GNU basename does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zbasename NAME [SUFFIX]
    \\  or:  zbasename OPTION... NAME...
    \\Print NAME with any leading directory components removed.
    \\If specified, also remove a trailing SUFFIX.
    \\
    \\  -a, --multiple       support multiple arguments and treat each as a NAME
    \\  -s, --suffix=SUFFIX  remove a trailing SUFFIX; implies -a
    \\  -z, --zero           end each output line with NUL, not newline
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
    \\Examples:
    \\  zbasename /usr/bin/sort          -> "sort"
    \\  zbasename include/stdio.h .h     -> "stdio"
    \\  zbasename -s .h include/stdio.h  -> "stdio"
    \\  zbasename -a any/str1 any/str2   -> "str1" followed by "str2"
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zbasename", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { multiple, suffix, zero, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .multiple, .s = 'a', .l = "multiple" },
        .{ .id = .suffix, .s = 's', .l = "suffix", .arg = .required },
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    // A suffix may start with "-".
    p.posix = true;
    var multiple = false;
    var suffix: []const u8 = "";
    var end: u8 = '\n';
    while (p.next()) |x| switch (x.id) {
        .multiple => multiple = true,
        .suffix => {
            suffix = x.value.?;
            multiple = true;
        },
        .zero => end = 0,
        .help => core.help(),
        .version => core.version(),
    };
    var names: []const []const u8 = p.operands.items;
    if (names.len == 0) core.usageErr(1, "missing operand", .{});
    if (!multiple) {
        if (names.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(names[2])});
        if (names.len == 2) suffix = names[1];
        names = names[0..1];
    }
    for (names) |n| {
        var b = core.copy.baseName(n);
        if (b.len > suffix.len and b[0] != '/' and std.mem.endsWith(u8, b, suffix)) b = b[0 .. b.len - suffix.len];
        core.out.write(b);
        core.out.byte(end);
    }
    return 0;
}
