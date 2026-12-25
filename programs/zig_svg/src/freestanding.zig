//! Compiled for targets without an operating system: anything in the core that needs one, or
//! libc, fails to build.

const std = @import("std");
const svg = @import("root.zig");

export fn zig_svg_draw(memory: [*]u8, memory_len: usize, source: [*]const u8, source_len: usize, pixels: [*]u32, width: u32, height: u32) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    const surface = svg.Surface.fromSlice(pixels[0 .. @as(usize, width) * height], width, height, width) catch return false;
    var s = svg.Svg.parse(gpa, source[0..source_len], .{}) catch return false;
    defer s.deinit(gpa);
    s.draw(gpa, surface, .{}) catch return false;
    return true;
}
