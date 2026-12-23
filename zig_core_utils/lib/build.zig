//! Tests of the shared module: `zig build test`, with -Dtarget for another system.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const t = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .linux,
    }) });
    b.step("test", "Run the shared module's tests").dependOn(&b.addRunArtifact(t).step);
    b.step("install-test", "Install the test program").dependOn(&b.addInstallArtifact(t, .{}).step);
}
