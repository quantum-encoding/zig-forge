//! All of the library behind three functions, to compile it where there is no operating
//! system. They take the memory that they may use.

const std = @import("std");
const regex = @import("root.zig");

pub const panic = std.debug.no_panic;

export fn regex_find(pattern: [*]const u8, pattern_len: usize, text: [*]const u8, text_len: usize, memory: [*]u8, memory_len: usize, longest: bool, places: *[20]usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    var re = regex.compile(gpa, pattern[0..pattern_len], .{ .longest = longest }) catch return 0;
    var s = regex.Scratch.init(gpa, &re) catch return 0;
    if (!re.isMatch(&s, text[0..text_len])) return 0;
    var groups: [10]?regex.Span = undefined;
    var it = re.iterator(&s, text[0..text_len]);
    _ = it.nextCaptures(&groups) orelse return 0;
    for (groups, 0..) |g, i| {
        places[2 * i] = if (g) |x| x.start else text_len + 1;
        places[2 * i + 1] = if (g) |x| x.end else text_len + 1;
    }
    return re.groupCount(0);
}

export fn regex_set(a: [*]const u8, a_len: usize, b: [*]const u8, b_len: usize, text: [*]const u8, text_len: usize, memory: [*]u8, memory_len: usize) u32 {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    var re = regex.compileSet(gpa, &.{ a[0..a_len], b[0..b_len] }, .{}, null) catch return 0;
    var s = regex.Scratch.init(gpa, &re) catch return 0;
    var hits: [2]bool = undefined;
    re.matchSet(&s, text[0..text_len], &hits);
    return @intFromBool(hits[0]) | @as(u32, @intFromBool(hits[1])) << 1;
}

export fn regex_replace(pattern: [*]const u8, pattern_len: usize, text: [*]const u8, text_len: usize, with: [*]const u8, with_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    var re = regex.compile(gpa, pattern[0..pattern_len], .{}) catch return 0;
    var s = regex.Scratch.init(gpa, &re) catch return 0;
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    re.replaceAll(&s, text[0..text_len], with[0..with_len], &w) catch return 0;
    var st: regex.Stream = regex.Stream.init(gpa, &re, .{}) catch return 0;
    st.push(text[0..text_len]) catch return 0;
    st.finish();
    while (st.next(&.{}) catch return 0) |_| {}
    return w.end;
}
