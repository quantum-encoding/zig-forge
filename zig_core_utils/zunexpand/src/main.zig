//! zunexpand - turn blanks into tabs, as GNU unexpand does.

const std = @import("std");
const core = @import("core");
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zunexpand [OPTION]... [FILE]...
    \\Convert blanks in each FILE to tabs, writing to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -a, --all        convert all blanks, instead of just initial blanks
    \\      --first-only convert only leading sequences of blanks (overrides -a)
    \\  -t, --tabs=N     have tabs N characters apart instead of 8 (enables -a)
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
    return core.start(i, "zunexpand", help, run);
}

const O = enum { all, first_only, tabs, comma, digits, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .s = 'a', .l = "all" },
    .{ .id = .first_only, .l = "first-only" },
    .{ .id = .tabs, .s = 't', .l = "tabs", .arg = .required },
    .{ .id = .comma, .s = ',' },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digits, .s = c };
    break :digits d;
};

var buf: [65536]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var all = false;
    var first_only = false;
    var tabs: text.Tabs = .{};
    var value: ?u64 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .all => all = true,
        .first_only => first_only = true,
        .tabs => {
            all = true;
            tabs.parse(o.value.?);
        },
        .comma => {
            if (value) |v| tabs.add(v);
            value = null;
        },
        .digits => {
            const a = args[p.i - 1];
            const more = std.math.mul(u64, value orelse 0, 10) catch tooLarge();
            value = std.math.add(u64, more, a[a.len - 1 - p.cluster.len] - '0') catch tooLarge();
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (value) |v| tabs.add(v);
    tabs.finish();

    var in: text.Joined = .{ .names = text.files(p.operands.items) };
    var l: Line = .{};
    while (true) {
        const data = buf[0..in.read(&buf)];
        if (data.len == 0) break;
        var i: usize = 0;
        while (i < data.len) {
            if (data[i] != '\n' and !l.converting) {
                const end = std.mem.indexOfScalarPos(u8, data, i, '\n') orelse data.len;
                core.out.write(data[i..end]);
                i = end;
                continue;
            }
            l.put(data[i], &tabs, all and !first_only);
            i += 1;
        }
    }
    l.release();
    return in.status;
}

fn tooLarge() noreturn {
    core.die(1, "tab stop value is too large", .{});
}

const Line = struct {
    converting: bool = true,
    column: u64 = 0,
    index: usize = 0,
    /// Blanks not printed yet, because a tab may take their place.
    held: u64 = 0,
    /// The first held blank ended exactly at a stop, where one space is as short
    /// as a tab. It becomes a tab only if more blanks follow it.
    at_stop: bool = false,
    /// The first held blank has been turned into a tab.
    tab: bool = false,
    after_blank: bool = true,

    fn release(l: *Line) void {
        if (l.held == 0) return;
        if (l.held > 1 and l.at_stop) l.tab = true;
        if (l.tab) core.out.byte('\t');
        var n = l.held - @intFromBool(l.tab);
        while (n > 0) {
            const k: usize = @intCast(@min(n, 4096));
            core.out.splat(' ', k);
            n -= k;
        }
        l.held = 0;
        l.at_stop = false;
        l.tab = false;
    }

    fn put(l: *Line, c: u8, tabs: *const text.Tabs, all: bool) void {
        if (c == '\n') {
            l.release();
            core.out.byte(c);
            l.* = .{};
            return;
        }
        var shown = c;
        const blank = c == ' ' or c == '\t';
        if (blank) {
            if (tabs.next(l.column, &l.index)) |stop| {
                if (c == '\t') {
                    l.column = stop;
                    if (l.held > 0) l.tab = true;
                } else {
                    l.column += 1;
                    if (!(l.after_blank and l.column == stop)) {
                        if (l.column == stop) l.at_stop = true;
                        l.held += 1;
                        l.after_blank = true;
                        return;
                    }
                    // The blanks up to this stop become a tab.
                    shown = '\t';
                    if (l.held > 0) l.tab = true;
                }
                // Only a blank that ended at the stop before stays apart.
                l.held = @intFromBool(l.at_stop);
                if (l.held == 0) l.tab = false;
            } else l.converting = false;
        } else if (c == 0x08) {
            l.column -|= 1;
            l.index -|= 1;
        } else l.column += 1;
        l.release();
        l.after_blank = blank;
        l.converting = l.converting and (all or blank);
        core.out.byte(shown);
    }
};
