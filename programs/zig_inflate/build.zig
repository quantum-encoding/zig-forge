const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/lib.zig");
    _ = b.addModule("zig_inflate", .{ .root_source_file = root, .target = target, .optimize = optimize });
    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize }) });
    // The core utilities have a copy of this file; a test compares the two.
    tests.root_module.addAnonymousImport("core_inflate16", .{ .root_source_file = b.path("../../zig_core_utils/lib/core/inflate16.zig") });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
