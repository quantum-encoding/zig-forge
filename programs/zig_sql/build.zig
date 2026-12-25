const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zig_db = b.dependency("zig_db", .{ .target = target, .optimize = optimize }).module("zig_db");

    const mod = b.addModule("zig_sql", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zig_db", zig_db);

    const test_step = b.step("test", "Unit tests");
    const unit = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(unit).step);
}
