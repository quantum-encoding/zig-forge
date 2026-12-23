//! zprintenv - print environment variables, as GNU printenv does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zprintenv [OPTION]... [VARIABLE]...
    \\Print the values of the specified environment VARIABLE(s).
    \\If no VARIABLE is specified, print name and value pairs for them all.
    \\
    \\  -0, --null     end each output line with NUL, not newline
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zprintenv", help, run);
}

const O = enum { zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .zero, .s = '0', .l = "null" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var end: u8 = '\n';
    core.write_error_status = 2;
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = 2;
    while (p.next()) |o| switch (o.id) {
        .zero => end = 0,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) {
        for (core.environ) |e| {
            core.out.write(std.mem.span(e.?));
            core.out.byte(end);
        }
        return 0;
    }
    var status: u8 = 0;
    for (p.operands.items) |name| if (!put(name, end)) {
        status = 1;
    };
    return status;
}

/// Print every value of `name`; false if there is none. A name with "=" in it
/// can be no variable, although the text of the environment might match it.
fn put(name: []const u8, end: u8) bool {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null) return false;
    var found = false;
    for (core.environ) |e| {
        const s = std.mem.span(e.?);
        if (s.len <= name.len or s[name.len] != '=' or !std.mem.startsWith(u8, s, name)) continue;
        core.out.write(s[name.len + 1 ..]);
        core.out.byte(end);
        found = true;
    }
    return found;
}
