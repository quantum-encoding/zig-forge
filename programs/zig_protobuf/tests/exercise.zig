//! What the damaged-input test and the fuzzer do with one input.

const std = @import("std");
const pb = @import("protobuf");
const protos = @import("protos");

const Two = protos.@"two.proto";
const Three = protos.@"three.proto";
const Edition = protos.@"edition.proto";

pub const registry: pb.json.Registry = .{
    .messages = &.{pb.json.message(Three.Main)},
    .extensions = &.{ pb.json.extension(Two.extra_int), pb.json.extension(Two.extra_strings), pb.json.extension(Edition.closed_ext) },
};

/// Everything there is to do with one input. Errors are fine; reading past an end is not.
pub fn exercise(comptime T: type, arena: std.mem.Allocator, bytes: []const u8) !void {
    if (pb.decode(T, arena, bytes, .{ .max_memory = 1 << 20, .strings = .borrow })) |msg| {
        // What was accepted can be written, and what was written says the same again.
        const again = pb.encodeAlloc(arena, msg) catch |err| return if (err != error.InvalidUtf8) err;
        const second = try pb.decode(T, arena, again, .{});
        if (!std.mem.eql(u8, again, try pb.encodeAlloc(arena, second))) return error.NotTheSameAgain;
        if (pb.json.encodeAlloc(arena, msg, .{ .registry = registry })) |text| {
            _ = pb.json.decode(T, arena, text, .{ .registry = registry }) catch |err| {
                // Unknown values of closed enums and the like never come this far.
                std.debug.print("written but not read: {s}\n", .{text});
                return err;
            };
        } else |_| {}
    } else |_| {}
    if (pb.json.decode(T, arena, bytes, .{ .registry = registry, .max_memory = 1 << 20, .ignore_unknown = true })) |msg| {
        const text = try pb.json.encodeAlloc(arena, msg, .{ .registry = registry });
        _ = try pb.json.decode(T, arena, text, .{ .registry = registry });
    } else |_| {}
}

pub const cases = @embedFile("golden/cases.txt");
