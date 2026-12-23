//! zecho - print its arguments, as GNU echo does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zecho [SHORT-OPTION]... [STRING]...
    \\  or:  zecho LONG-OPTION
    \\Echo the STRING(s) to standard output.
    \\
    \\  -n             do not output the trailing newline
    \\  -e             enable interpretation of backslash escapes
    \\  -E             disable interpretation of backslash escapes (default)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\If -e is in effect, the following sequences are recognized:
    \\
    \\  \\      backslash
    \\  \a      alert (BEL)
    \\  \b      backspace
    \\  \c      produce no further output
    \\  \e      escape
    \\  \f      form feed
    \\  \n      new line
    \\  \r      carriage return
    \\  \t      horizontal tab
    \\  \v      vertical tab
    \\  \0NNN   byte with octal value NNN (1 to 3 digits)
    \\  \xHH    byte with hexadecimal value HH (1 to 2 digits)
    \\
    \\With POSIXLY_CORRECT set, escapes are always interpreted, and options are
    \\read only when the first one is -n.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zecho", help, run);
}

fn run(all: []const []const u8) u8 {
    var args = all;
    const posix = core.getenv("POSIXLY_CORRECT") != null;
    var escapes = posix;
    var newline = true;
    if (!posix and args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) core.help();
        if (std.mem.eql(u8, args[0], "--version")) core.version();
    }
    if (!posix or (args.len > 0 and std.mem.eql(u8, args[0], "-n"))) {
        // An argument is options only if every letter of it is one.
        while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
            const letters = args[0][1..];
            if (std.mem.indexOfNone(u8, letters, "neE") != null) break;
            for (letters) |c| switch (c) {
                'n' => newline = false,
                'e' => escapes = true,
                else => escapes = false,
            };
        }
    }
    const out = core.out;
    for (args, 0..) |a, i| {
        if (i > 0) out.byte(' ');
        if (!escapes) out.write(a) else if (!expand(a)) return 0;
    }
    if (newline) out.byte('\n');
    return 0;
}

/// Print `s` with its escapes. False after \c, which ends all output.
fn expand(s: []const u8) bool {
    const out = core.out;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c != '\\' or i == s.len) {
            out.byte(c);
            continue;
        }
        const e = s[i];
        i += 1;
        switch (e) {
            'a' => out.byte(7),
            'b' => out.byte(8),
            'c' => return false,
            'e' => out.byte(27),
            'f' => out.byte(12),
            'n' => out.byte('\n'),
            'r' => out.byte('\r'),
            't' => out.byte('\t'),
            'v' => out.byte(11),
            '\\' => out.byte('\\'),
            'x' => {
                const v = number(s, &i, 16, 2) orelse {
                    out.write("\\x");
                    continue;
                };
                out.byte(@truncate(v));
            },
            '0' => out.byte(@truncate(number(s, &i, 8, 3) orelse 0)),
            '1'...'7' => {
                i -= 1;
                out.byte(@truncate(number(s, &i, 8, 3).?));
            },
            else => {
                out.byte('\\');
                out.byte(e);
            },
        }
    }
    return true;
}

fn number(s: []const u8, i: *usize, base: u8, most: usize) ?u32 {
    var v: ?u32 = null;
    for (0..most) |_| {
        if (i.* == s.len) break;
        const d = std.fmt.charToDigit(s[i.*], base) catch break;
        v = (v orelse 0) * base + d;
        i.* += 1;
    }
    return v;
}
