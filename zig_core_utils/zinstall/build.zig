const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "zinstall",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addAnonymousImport("cstat", .{
        .root_source_file = b.path("../lib/core/cstat.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run zinstall");
    run_step.dependOn(&run_cmd.step);

    // --- Tests ---------------------------------------------------------------
    // Externally anchored against the real GNU `install` binary. The test needs
    // to invoke the freshly built zinstall, so it depends on the install step
    // and is told the installed binary path via build options.
    const options = b.addOptions();
    if (@hasDecl(std.Build, "getInstallPath")) options.addOption([]const u8, "zinstall_path", b.getInstallPath(.bin, "zinstall")) else options.addOptionPath("zinstall_path", exe.getEmittedBin());

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/gnu_parity_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addOptions("build_options", options);

    const tests = b.addTest(.{ .root_module = test_mod });

    const run_tests = b.addRunArtifact(tests);
    // Ensure the zinstall binary is installed before the differential tests run.
    run_tests.step.dependOn(b.getInstallStep());

    const test_step = b.step("test", "Run zinstall tests (differential vs GNU install)");
    test_step.dependOn(&run_tests.step);
    // The tests compile parts of the program and need the same module.
    for ([_]*std.Build.Module{ tests.root_module }) |m| m.addAnonymousImport("cstat", .{
        .root_source_file = b.path("../lib/core/cstat.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}
