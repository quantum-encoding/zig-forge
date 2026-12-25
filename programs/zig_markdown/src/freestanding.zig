//! All of the core behind one function, to compile it where there is no operating system.

const std = @import("std");
const md = @import("root.zig");

pub const panic = std.debug.no_panic;

export fn markdown(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize, as: u32) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    var doc = md.parse(gpa, in[0..in_len], .gfm) catch return 0;
    defer doc.deinit();
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    switch (as) {
        0 => md.html.render(&doc, &w, .{ .raw_html = .sanitize }) catch return 0,
        1 => md.text.render(&doc, &w) catch return 0,
        else => md.terminal.render(&doc, gpa, &w, .{ .styles = true }) catch return 0,
    }
    return w.end;
}
