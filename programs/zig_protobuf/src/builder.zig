//! Memory for a message being decoded: slices that grow in an arena, and one budget for all of it.

const std = @import("std");
const schema = @import("schema.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// The message would take more than `max_memory`.
    MemoryLimit,
};

pub const FinishError = error{
    /// A required field is not there.
    MissingRequired,
    /// A key twice in one JSON object.
    DuplicateKey,
};

pub const Builder = struct {
    arena: Allocator,
    left: usize,

    pub fn alloc(b: *Builder, comptime E: type, n: usize) Error![]E {
        const size = std.math.mul(usize, @sizeOf(E), n) catch return error.MemoryLimit;
        if (size > b.left) return error.MemoryLimit;
        b.left -= size;
        return b.arena.alloc(E, n);
    }

    pub fn dupe(b: *Builder, bytes: []const u8) Error![]const u8 {
        if (bytes.len == 0) return "";
        const own = try b.alloc(u8, bytes.len);
        @memcpy(own, bytes);
        return own;
    }

    pub fn create(b: *Builder, comptime M: type) Error!*M {
        const one = &(try b.alloc(M, 1))[0];
        one.* = .{};
        return one;
    }

    /// What `extend` allocated for a slice that is now `len` long, or less than that.
    fn room(comptime E: type, len: usize) usize {
        if (len == 0) return 0;
        const least: usize = if (@sizeOf(E) == 1) 16 else if (@sizeOf(E) <= 32) 4 else 1;
        return std.math.ceilPowerOfTwo(usize, @max(len, least)) catch len;
    }

    /// Makes `slice` `n` longer and returns the new part. The slice must be empty or come from
    /// this function: its room is known from its length alone.
    pub fn extend(b: *Builder, comptime E: type, slice: *[]const E, n: usize) Error![]E {
        const old = slice.*;
        if (n == 0) return &.{};
        const len = std.math.add(usize, old.len, n) catch return error.MemoryLimit;
        if (len <= room(E, old.len)) {
            const whole = @constCast(old.ptr)[0..len];
            slice.* = whole;
            return whole[old.len..];
        }
        const whole = try b.alloc(E, room(E, len));
        @memcpy(whole[0..old.len], old);
        slice.* = whole[0..len];
        return whole[old.len..len];
    }

    pub fn append(b: *Builder, comptime E: type, slice: *[]const E, value: E) Error!void {
        (try b.extend(E, slice, 1))[0] = value;
    }
};

pub const Finish = struct {
    check_required: bool = true,
    reject_duplicates: bool = false,
};

/// Sorts the maps and looks for missing required fields. It is a pass of its own because a
/// message may arrive in many parts: sorting after each of them would let a short input cost
/// quadratic time.
pub fn finish(comptime T: type, msg: *T, options: Finish) FinishError!void {
    if (comptime !schema.needsFinish(T)) return;
    inline for (T._pb.fields) |f| try finishField(T, f, msg, options);
}

noinline fn finishField(comptime T: type, comptime f: schema.Field, msg: *T, options: Finish) FinishError!void {
    const M = schema.Element(T, f);
    const deep = comptime f.kind.isMessage() and schema.needsFinish(M);
    if (f.oneof) |o| {
        if (deep) if (@field(msg, o)) |u| switch (u) {
            inline else => |p, t| if (comptime std.mem.eql(u8, @tagName(t), f.name)) try finish(M, @constCast(p), options),
        };
        return;
    }
    const slot = &@field(msg, f.name);
    switch (f.card) {
        .implicit => {},
        .explicit, .required => {
            if (slot.*) |p| {
                if (deep) try finish(M, @constCast(p), options);
            } else if (f.card == .required and options.check_required) return error.MissingRequired;
        },
        .repeated => if (deep) for (@constCast(slot.*)) |*m| try finish(M, m, options),
        .map => {
            const entries = @constCast(slot.entries);
            const n = @TypeOf(slot.*).sort(entries);
            if (options.reject_duplicates and n != entries.len) return error.DuplicateKey;
            slot.* = .{ .entries = entries[0..n], .sorted = true };
            if (deep) for (entries[0..n]) |*e| try finish(M, &e.value, options);
        },
    }
}
