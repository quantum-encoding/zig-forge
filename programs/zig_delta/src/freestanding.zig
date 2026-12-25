//! All of the core behind four functions, to compile it where there is no operating
//! system. They take the memory that they may use.

const std = @import("std");
const delta = @import("root.zig");

pub const panic = std.debug.no_panic;

export fn delta_diff(old: [*]const u8, old_len: usize, new: [*]const u8, new_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const b = delta.diff(fixed.allocator(), old[0..old_len], new[0..new_len], .{}) catch return 0;
    if (b.len > out_len) return 0;
    @memcpy(out[0..b.len], b);
    return b.len;
}

export fn delta_apply(old: [*]const u8, old_len: usize, patch: [*]const u8, patch_len: usize, hash: *const [32]u8, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const source = old[0..old_len];
    var a: delta.Applier = delta.Applier.init(fixed.allocator(), .of(&source), .{ .expected = .{ .size = out_len, .hash = hash.* } }) catch return false;
    defer a.deinit();
    const s = a.apply(patch[0..patch_len], out[0..out_len]) catch return false;
    return s.done;
}

export fn delta_bspatch(old: [*]const u8, old_len: usize, patch: [*]const u8, patch_len: usize, hash: *const [32]u8, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const source = old[0..old_len];
    const p = patch[0..patch_len];
    var b: delta.Bsdiff = delta.Bsdiff.init(fixed.allocator(), .of(&source), .of(&p), .{ .expected = .{ .size = out_len, .hash = hash.* } }) catch return false;
    defer b.deinit();
    const s = b.read(out[0..out_len]) catch return false;
    return s.done;
}

export fn delta_merge(base: [*]const u8, base_len: usize, ours: [*]const u8, ours_len: usize, theirs: [*]const u8, theirs_len: usize, out: [*]u8, out_len: *usize, memory: [*]u8, memory_len: usize) isize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const r = delta.text.merge(fixed.allocator(), base[0..base_len], ours[0..ours_len], theirs[0..theirs_len], .{}) catch return -1;
    if (r.text.len > out_len.*) return -1;
    @memcpy(out[0..r.text.len], r.text);
    out_len.* = r.text.len;
    return @intCast(r.conflicts);
}
