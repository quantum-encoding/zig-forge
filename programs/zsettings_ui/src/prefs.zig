//! What a user has set for their own desktop: `.config/zigix.conf` in their home. Lines of
//! `name = value`; `#` begins a comment. A line that is not known here stays as it is when another
//! is set.

const std = @import("std");

pub const path = ".config/zigix.conf";
/// A longer file is not one of these.
pub const max = 16 << 10;

pub const Name = enum {
    clock,
    @"plug-sounds",
    @"display-scale",
    bar,
    theme,
};

pub const Clock = enum { h24, h12 };

/// 24 hours, if nothing that is known says otherwise.
pub fn clock(text: []const u8) Clock {
    return if (std.mem.eql(u8, get(text, .clock) orelse "", "12h")) .h12 else .h24;
}

/// Whether a device that comes or goes is heard. Yes without the line; anything but a plain yes is no.
pub fn plugSounds(text: []const u8) bool {
    return std.mem.eql(u8, get(text, .@"plug-sounds") orelse return true, "yes");
}

/// How many times larger everything is drawn: 1, 2 or 3. Null: as it suits the screen.
pub fn scale(text: []const u8) ?u8 {
    const v = get(text, .@"display-scale") orelse return null;
    return if (v.len == 1 and v[0] >= '1' and v[0] <= '3') v[0] - '0' else null;
}

/// What the session's bar, or the theme, is called: whoever draws it knows which names there are, and what stands
/// for one it does not know. Empty without a line.
pub fn word(text: []const u8, name: enum { bar, theme }) []const u8 {
    return switch (name) {
        inline else => |n| get(text, @field(Name, @tagName(n))) orelse "",
    };
}

/// `wanted`, or the largest below it that leaves room on a screen of this size to undo it in.
pub fn fitting(wanted: u8, width: u32, height: u32) u8 {
    var s = wanted;
    while (s > 1 and (width / s < 640 or height / s < 400)) s -= 1;
    return s;
}

fn get(text: []const u8, name: Name) ?[]const u8 {
    return valueIn(text, @tagName(name));
}

/// The value in the last line that has the name; null without one. For any file of such lines.
pub fn valueIn(text: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| found = valueOf(l, name) orelse found;
    return found;
}

pub fn with(a: std.mem.Allocator, text: []const u8, name: Name, value: []const u8) error{OutOfMemory}![]u8 {
    return withValue(a, text, @tagName(name), value);
}

/// `text` with `name` set to `value`: in its line, or in a new one at the end.
pub fn withValue(a: std.mem.Allocator, text: []const u8, name: []const u8, value: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var done = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 and lines.peek() == null) break;
        if (valueOf(l, name) == null) {
            try out.print(a, "{s}\n", .{l});
        } else if (!done) {
            done = true;
            const comment = if (std.mem.indexOfScalar(u8, l, '#')) |i| l[i..] else "";
            try out.print(a, "{s} = {s}{s}{s}\n", .{ name, value, if (comment.len > 0) " " else "", comment });
        }
    }
    if (!done) try out.print(a, "{s} = {s}\n", .{ name, value });
    return out.toOwnedSlice(a);
}

fn valueOf(line: []const u8, name: []const u8) ?[]const u8 {
    const l = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
    const eq = std.mem.indexOfScalar(u8, l, '=') orelse return null;
    if (!std.mem.eql(u8, std.mem.trim(u8, l[0..eq], " \t"), name)) return null;
    return std.mem.trim(u8, l[eq + 1 ..], " \t\r");
}

/// The time of day as the user has it: "00:05" or "12:05 AM".
pub fn time(buf: *[8]u8, c: Clock, second_of_day: u32) []const u8 {
    const h = second_of_day / 3600 % 24;
    const m = second_of_day % 3600 / 60;
    return switch (c) {
        .h24 => std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ h, m }) catch unreachable,
        .h12 => std.fmt.bufPrint(buf, "{d}:{d:0>2} {s}", .{ if (h % 12 == 0) 12 else h % 12, m, if (h < 12) "AM" else "PM" }) catch unreachable,
    };
}
