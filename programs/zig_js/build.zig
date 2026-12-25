const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The engine: freestanding-safe, no libc. Allocator, clock, randomness and module loading
    // are the embedder's.
    const mod = b.addModule("zig_js", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const run_mod = b.createModule(.{ .root_source_file = b.path("tools/run.zig"), .target = target, .optimize = optimize });
    run_mod.addImport("zig_js", mod);
    b.installArtifact(b.addExecutable(.{ .name = "zig-js-run", .root_module = run_mod, .use_llvm = true, .use_lld = target.result.ofmt == .elf }));

    const unit = b.addTest(.{ .root_module = mod, .use_llvm = true, .use_lld = target.result.ofmt == .elf });
    b.step("test", "Unit tests").dependOn(&b.addRunArtifact(unit).step);
}
