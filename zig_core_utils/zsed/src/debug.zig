//! The --debug option: the program in canonical form, and what each step does.

const std = @import("std");
const core = @import("core");
const script = @import("script.zig");

const out = core.out;

fn escaped(s: []const u8) void {
    for (s) |c| switch (c) {
        '\n' => out.write("\\n"),
        '\\' => out.write("\\\\"),
        else => out.byte(c),
    };
}

fn regex(re: *const script.Re) void {
    out.byte('/');
    for (re.src) |c| switch (c) {
        '\n' => out.write("\\n"),
        '/' => out.write("\\/"),
        '\\' => out.write("\\\\"),
        else => out.byte(c),
    };
    out.byte('/');
}

fn address(a: script.Addr) void {
    switch (a) {
        .line => |n| out.print("{d}", .{n}),
        .step => |s| out.print("{d}~{d}", .{ s.first, s.step }),
        .last => out.byte('$'),
        .plus => |n| out.print("+{d}", .{n}),
        .multiple => |n| out.print("~{d}", .{n}),
        .re => |r| {
            regex(r);
            if (r.icase) out.byte('I');
            if (r.multi) out.byte('M');
        },
    }
}

fn command(c: *const script.Command, depth: usize) void {
    out.splat(' ', depth * 2);
    if (c.a1) |a| {
        address(a);
        if (c.a2) |b| {
            out.byte(',');
            address(b);
        }
        if (c.neg) out.byte('!');
        out.byte(' ');
    }
    out.byte(c.c);
    switch (c.c) {
        'a', 'i', 'c' => {
            out.byte('\\');
            out.write(c.text orelse "\n");
        },
        ':' => out.write(c.text.?),
        'b', 't', 'T', 'e', 'r', 'R' => if (c.text.?.len > 0) out.print(" {s}", .{c.text.?}),
        'l', 'q', 'Q' => if (c.int) |n| out.print(" {d}", .{n}),
        'w', 'W' => out.print(" {s}", .{c.file.?.name}),
        's' => {
            regex(c.re);
            out.write(c.source);
            out.byte('/');
            if (c.re.icase) out.byte('i');
            if (c.re.multi) out.byte('m');
            if (c.global) out.byte('g');
            if (c.eval) out.byte('e');
            if (c.print > 0) out.byte('p');
            if (c.nth > 0) out.print("{d}", .{c.nth});
            if (c.file) |f| out.print("w{s}", .{f.name});
        },
        'y' => {
            out.byte('/');
            escaped(c.from);
            out.byte('/');
            escaped(c.to);
            out.byte('/');
        },
        else => {},
    }
    out.byte('\n');
}

pub fn program(cmds: []const script.Command) void {
    out.write("SED PROGRAM:\n");
    var depth: usize = 1;
    for (cmds) |*c| {
        if (c.c == '}') depth -= 1;
        command(c, depth);
        if (c.c == '{') depth += 1;
    }
}

fn space(label: []const u8, s: []const u8) void {
    out.write(label);
    escaped(s);
    out.byte('\n');
}

pub fn input(name: []const u8, line: u64, pattern: []const u8) void {
    out.print("INPUT:   '{s}' line {d}\n", .{ name, line });
    space("PATTERN: ", pattern);
}

pub fn step(cmds: []const script.Command, pc: usize) void {
    var depth: usize = 0;
    for (cmds[0 .. pc + 1]) |*c| {
        if (c.c == '}') depth -= 1;
        if (c == &cmds[pc]) break;
        if (c.c == '{') depth += 1;
    }
    out.write("COMMAND: ");
    command(&cmds[pc], depth);
}

/// Show the spaces after a command that may have changed them.
pub fn after(c: u8, pattern: []const u8, hold: []const u8) void {
    switch (c) {
        'g', 'G', 'h', 'H', 'n', 'N', 's', 'x', 'y', 'z', 'e' => {},
        else => return,
    }
    space("PATTERN: ", pattern);
    if (hold.len > 0 and std.mem.indexOfScalar(u8, "gGhHx", c) != null) space("HOLD:    ", hold);
}

pub fn registers(s: []const u8, caps: []const ?core.regex.Span) void {
    out.write("MATCHED REGEX REGISTERS\n");
    for (caps, 0..) |c, i| if (c) |x| out.print("  regex[{d}] = {d}-{d} '{s}'\n", .{ i, x.start, x.end, s[x.start..x.end] });
}
