const std = @import("std");

/// input-guardian for Linux (/dev/input) and macOS (IOHIDManager).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const module = b.createModule(.{
        .root_source_file = b.path("input-guardian.zig"),
        .target = target,
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    if (target.result.os.tag == .macos) {
        module.linkFramework("IOKit", .{});
        module.linkFramework("CoreFoundation", .{});
    }
    b.installArtifact(b.addExecutable(.{ .name = "input-guardian", .root_module = module }));
}
