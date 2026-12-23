const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Checked gzip/zlib decoding and HTTP body reading.
    const inflate = b.createModule(.{ .root_source_file = b.path("../../zig_inflate/src/lib.zig") });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const exe = b.addExecutable(.{
        .name = "cognitive-ingest",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    // Tests — exercise the SurrealQL CONTENT builder (injection guard).
    const test_step = b.step("test", "Run cognitive-ingest tests");
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}
