const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "ztruncate",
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
    const run_step = b.step("run", "Run ztruncate");
    run_step.dependOn(&run_cmd.step);

    // Unit tests for the pure size-parsing / arithmetic logic in main.zig.
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // GNU parity tests: shell out to the installed ztruncate binary and diff
    // its exit code + resulting file sizes against the real GNU coreutils
    // `truncate` binary.
    const test_options = b.addOptions();
    if (@hasDecl(std.Build, "getInstallPath")) {
        test_options.addOption([]const u8, "ztruncate_bin", b.getInstallPath(.bin, "ztruncate"));
    } else {
        // Zig 0.17: the install prefix is known only at make time, so the path is resolved lazily.
        test_options.addOptionPathUntracked("ztruncate_bin", .{ .relative = .{ .base = .install_bin, .sub_path = "ztruncate" } });
    }

    const parity_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gnu_parity_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    parity_tests.root_module.addOptions("build_options", test_options);

    const run_parity_tests = b.addRunArtifact(parity_tests);
    run_parity_tests.step.dependOn(b.getInstallStep());

    const test_step = b.step("test", "Run unit + GNU parity tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_parity_tests.step);
    // The tests compile parts of the program and need the same module.
    for ([_]*std.Build.Module{ unit_tests.root_module, parity_tests.root_module }) |m| m.addAnonymousImport("cstat", .{
        .root_source_file = b.path("../lib/core/cstat.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}
