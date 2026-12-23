//! Written by ../lib/convert-build.sh. Links no libc on Linux; see ../GUIDE.md.
const std = @import("std");

const tool = "zbench";
/// A shell script with the comparison tests, for tools that have no Zig ones.
const script: ?[]const u8 = "test/gnu_parity.sh";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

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
            .imports = &.{.{ .name = "core", .module = core }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    // The tests run the built program next to the GNU one and compare results.
    const step = b.step("test", "Run the GNU comparison tests");
    if (script) |s| {
        const c = b.addSystemCommand(&.{"bash"});
        c.addFileArg(b.path(s));
        c.addArtifactArg(exe);
        step.dependOn(&c.step);
        return;
    }
    const options = b.addOptions();
    options.addOptionPath(tool ++ "_exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/gnu_parity_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    tests.root_module.addOptions("build_options", options);
    step.dependOn(&b.addRunArtifact(tests).step);
}
