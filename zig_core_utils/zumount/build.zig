//! umount. What it shares with mount are modules of ../zmount. Links no libc on Linux.
const std = @import("std");

const tool = "zumount";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    const mnt = b.createModule(.{
        .root_source_file = b.path("../zmount/src/mnt.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const core = b.createModule(.{
        .root_source_file = b.path("../lib/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
    });
    const kernel = b.createModule(.{
        .root_source_file = b.path("../zmount/src/kernel.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "mnt", .module = mnt } },
    });
    const exe = b.addExecutable(.{
        .name = tool,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = libc,
            .strip = strip,
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "mnt", .module = mnt }, .{ .name = "kernel", .module = kernel } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const step = b.step("test", "Run the tests that need no rights");
    const options = b.addOptions();
    options.addOptionPath("zumount_exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    }) });
    tests.root_module.addOptions("build_options", options);
    step.dependOn(&b.addRunArtifact(tests).step);
}
