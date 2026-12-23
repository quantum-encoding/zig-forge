//! zexpand - turn tabs into spaces, as GNU expand does.

const std = @import("std");
const core = @import("core");
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zexpand [OPTION]... [FILE]...
    \\Convert tabs in each FILE to spaces, writing to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -i, --initial    do not convert tabs after non blanks
    \\  -t, --tabs=N     have tabs N characters apart, not 8
    \\  -t, --tabs=LIST  use comma separated list of tab positions. The last one can
    \\                     be /N for a stop at every multiple of N after the others,
    \\                     or +N for one every N columns after the last of them
    \\      --help       display this help and exit
    \\      --version    output version information and exit
    \\
    \\-N and -LIST are old forms of -t. A character is a single byte.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zexpand", help, run);
}

const O = enum { initial, tabs, digits, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .initial, .s = 'i', .l = "initial" },
    .{ .id = .tabs, .s = 't', .l = "tabs", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digits, .s = c, .arg = .optional };
    break :digits d;
};

var buf: [65536]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var initial = false;
    var tabs: text.Tabs = .{};
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .initial => initial = true,
        .tabs => tabs.parse(o.value.?),
        .digits => {
            const a = args[p.i - 1];
            tabs.parse(a[a.len - 1 - (if (o.value) |v| v.len else 0) ..]);
        },
        .help => core.help(),
        .version => core.version(),
    };
    tabs.finish();

    const out = core.out;
    var in: text.Joined = .{ .names = text.files(p.operands.items) };
    var column: u64 = 0;
    var index: usize = 0;
    var converting = true;
    while (true) {
        const data = buf[0..in.read(&buf)];
        if (data.len == 0) return in.status;
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            if (c == '\n') {
                out.byte(c);
                i += 1;
                column = 0;
                index = 0;
                converting = true;
                continue;
            }
            if (!converting) {
                const end = std.mem.indexOfScalarPos(u8, data, i, '\n') orelse data.len;
                out.write(data[i..end]);
                i = end;
                continue;
            }
            switch (c) {
                '\t' => {
                    const to = tabs.next(column, &index) orelse column + 1;
                    // Counted in pieces, so that failing output ends even a vast tab.
                    while (column < to and !out.failed()) {
                        const n: usize = @intCast(@min(to - column, 4096));
                        out.splat(' ', n);
                        column += n;
                    }
                },
                0x08 => {
                    out.byte(c);
                    column -|= 1;
                    index -|= 1;
                },
                else => {
                    // Ordinary text goes through as it is.
                    var end = i + 1;
                    if (!initial) while (end < data.len and data[end] >= ' ') {
                        end += 1;
                    };
                    out.write(data[i..end]);
                    column += end - i;
                    if (initial and c != ' ') converting = false;
                    i = end;
                    continue;
                },
            }
            i += 1;
        }
    }
}
