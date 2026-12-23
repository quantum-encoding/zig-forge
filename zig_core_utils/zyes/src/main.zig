//! zyes - print a line until stopped, as GNU yes does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zyes [STRING]...
    \\Repeatedly output a line with all specified STRING(s), or 'y'.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zyes", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    const words = p.operands.items;
    const line = std.mem.join(core.arena, " ", if (words.len > 0) words else &.{"y"}) catch core.oom();
    // Many copies in each write, and always whole lines.
    const copies = @max(1, 65536 / (line.len + 1));
    const block = core.alloc(u8, copies * (line.len + 1));
    for (0..copies) |i| {
        const to = block[i * (line.len + 1) ..][0 .. line.len + 1];
        @memcpy(to[0..line.len], line);
        to[line.len] = '\n';
    }
    while (true) sys.writeAll(1, block) catch |e| {
        core.fail(e, "standard output", .{});
        return 1;
    };
}
