//! zip. The ZIP format itself is the module of ../zunzip. Links no libc on Linux.
const std = @import("std");

const tool = "zzip";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    const zip = b.addModule("zip", .{
        .root_source_file = b.path("../zunzip/src/zip.zig"),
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
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "zip", .module = zip } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const options = b.addOptions();
    options.addOptionPath("zzip_exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .imports = &.{.{ .name = "zip", .module = zip }},
    }) });
    tests.root_module.addOptions("build_options", options);
    b.step("test", "Run the tests that need no other program").dependOn(&b.addRunArtifact(tests).step);

    // Info-ZIP and CPython against this program, both ways, and hostile archives.
    const anchors = b.step("anchors", "Compare with zip, unzip and python3, which must be installed");
    const c = b.addSystemCommand(&.{ "python3", "-I" });
    c.addFileArg(b.path("test/anchors.py"));
    c.addArtifactArg(exe);
    c.has_side_effects = true;
    anchors.dependOn(&c.step);

    const big = b.step("anchors-big", "The same with files of 4 GiB, which takes minutes and 4.3 GB");
    const g = b.addSystemCommand(&.{ "python3", "-I" });
    g.addFileArg(b.path("test/anchors.py"));
    g.addArtifactArg(exe);
    g.addArg("--big");
    g.has_side_effects = true;
    big.dependOn(&g.step);
}
