const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Reusable server core, consumable by other in-tree programs.
    const zerve = b.addModule("zerve", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // sockets via std.c
    });

    // Benchmark binary — serves the Anton Putra /api/devices endpoint.
    // The optional HTTPS listener (Config.tls).
    zerve.addImport("zig_tls", b.createModule(.{
        .root_source_file = b.path("../zig_tls/src/root.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_module.addImport("zerve", zerve);
    const exe = b.addExecutable(.{
        .name = "zerve-bench",
        .root_module = exe_module,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |args| run.addArgs(args);
    const run_step = b.step("run", "Run the zerve benchmark server");
    run_step.dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = zerve });
    zerve.addAnonymousImport("zig_tls_test_keys", .{ .root_source_file = b.path("../zig_tls/src/test_keys.zig") }); // tests only
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run zerve tests");
    test_step.dependOn(&run_tests.step);
}
