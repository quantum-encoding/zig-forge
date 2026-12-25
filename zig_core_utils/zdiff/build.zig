//! Links no libc on Linux; see ../GUIDE.md. It follows ../lib/build.zig.in, and adds the
//! module `zdiff` for other programs and the module's own tests.
const std = @import("std");

const tool = "zdiff";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    // The comparison itself: no operating system, no dependencies.
    const lib = b.addModule(tool, .{
        .root_source_file = b.path("src/diff.zig"),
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
    const exe = b.addExecutable(.{
        .name = tool,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = libc,
            .strip = strip,
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = tool, .module = lib } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);
}
