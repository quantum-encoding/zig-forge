const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");

/// Words of a skewed distribution, many with common beginnings.
pub fn text(rnd: std.Random, gpa: std.mem.Allocator, words: usize, vocabulary: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..words) |_| try out.print(gpa, "{s} ", .{word(rnd, vocabulary)});
    return out.toOwnedSlice(gpa);
}

const syllables = [_][]const u8{ "ba", "co", "di", "fu", "ga", "ke", "lo", "mi", "no", "pa", "re", "su", "ta", "vi", "zo" };
var word_buf: [16]u8 = undefined;

/// Valid until the next call.
pub fn word(rnd: std.Random, vocabulary: u32) []const u8 {
    const u = rnd.float(f64);
    // Rank r with a probability of about 1/r.
    var r: u32 = @intFromFloat(@exp(u * @log(@as(f64, @floatFromInt(vocabulary)))));
    var n: usize = 0;
    while (true) {
        const s = syllables[r % syllables.len];
        @memcpy(word_buf[n..][0..2], s);
        n += 2;
        r /= syllables.len;
        if (r == 0) return word_buf[0..n];
    }
}

/// A query over the same words.
pub fn randomQuery(rnd: std.Random, gpa: std.mem.Allocator, vocabulary: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const n = rnd.intRangeAtMost(usize, 1, 5);
    for (0..n) |i| {
        if (i > 0) try out.appendSlice(gpa, switch (rnd.uintLessThan(u8, 6)) {
            0 => " AND ",
            1 => " OR ",
            else => " ",
        });
        switch (rnd.uintLessThan(u8, 10)) {
            0 => try out.append(gpa, '+'),
            1 => if (n > 1) try out.append(gpa, '-'),
            else => {},
        }
        switch (rnd.uintLessThan(u8, 8)) {
            0 => {
                try out.print(gpa, "\"{s} ", .{word(rnd, vocabulary)});
                try out.print(gpa, "{s}\"", .{word(rnd, 10)});
            },
            1 => {
                const w = word(rnd, vocabulary);
                try out.print(gpa, "{s}*", .{w[0..rnd.intRangeAtMost(usize, 1, w.len)]});
            },
            2 => {
                try out.print(gpa, "({s} ", .{word(rnd, vocabulary)});
                try out.print(gpa, "+{s})", .{word(rnd, vocabulary)});
            },
            else => try out.print(gpa, "{s}", .{word(rnd, vocabulary)}),
        }
    }
    return out.toOwnedSlice(gpa);
}
