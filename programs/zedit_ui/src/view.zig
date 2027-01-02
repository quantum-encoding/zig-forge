//! How the user wants a text shown: `.config/ztext.conf` in their home, in lines of `name = value` as
//! the desktop's own settings are. What is missing, not known or damaged is as it is without the file.

const std = @import("std");
const prefs = @import("prefs");
const sizes = @import("area.zig").sizes;
const usual_size = @import("area.zig").usual_size;

pub const path = ".config/ztext.conf";
/// A longer file is not one of these.
pub const max = prefs.max;

pub const View = struct {
    wrap: bool = true,
    numbers: bool = false,
    /// By its place in `area.sizes`.
    size: usize = usual_size,

    pub fn of(text: []const u8) View {
        const size = prefs.valueIn(text, "text-size") orelse "";
        const known = size.len == 1 and size[0] >= '1' and size[0] < '1' + sizes.len;
        return .{
            .wrap = yes(text, "wrap-lines", true),
            .numbers = yes(text, "line-numbers", false),
            .size = if (known) size[0] - '1' else usual_size,
        };
    }

    fn yes(text: []const u8, name: []const u8, usual: bool) bool {
        const v = prefs.valueIn(text, name) orelse return usual;
        return if (std.mem.eql(u8, v, "yes")) true else if (std.mem.eql(u8, v, "no")) false else usual;
    }

    /// `text` with this in it. Its other lines stay.
    pub fn in(v: View, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
        const one = try prefs.withValue(a, text, "wrap-lines", if (v.wrap) "yes" else "no");
        defer a.free(one);
        const two = try prefs.withValue(a, one, "line-numbers", if (v.numbers) "yes" else "no");
        defer a.free(two);
        return prefs.withValue(a, two, "text-size", &.{'1' + @as(u8, @intCast(v.size))});
    }
};
