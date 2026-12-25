const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The client core: no I/O, no clock, no allocation.
    const mod = b.addModule("zntp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The program. Static and without libc on Linux, as Zigix needs it.
    const exe = b.addExecutable(.{
        .name = "zntp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = if (optimize == Optimize.ReleaseSmall) true else null,
        }),
    });
    b.installArtifact(exe);

    const probe = b.addExecutable(.{ .name = "nts-probe", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/nts_probe.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    probe.root_module.addImport("zntp", mod);
    b.step("nts-probe", "Build the helper of tools/chrony_nts.py").dependOn(&b.addInstallArtifact(probe, .{}).step);

    const test_step = b.step("test", "Vectors, simulated networks, hostile input; freestanding compile check");
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zntp", mod);
    suite_mod.addAnonymousImport("chrony.txt", .{ .root_source_file = b.path("vectors/chrony.txt") });
    suite_mod.addAnonymousImport("chrony_nts.txt", .{ .root_source_file = b.path("vectors/chrony_nts.txt") });
    suite_mod.addAnonymousImport("zntp.conf.example", .{ .root_source_file = b.path("zntp.conf.example") });
    const suite = b.addTest(.{ .root_module = suite_mod, .use_llvm = true, .use_lld = target.result.os.tag == .linux });
    const suite_step = b.step("suite", "Only the tests, without the compile checks (tools/mutate.py)");
    suite_step.dependOn(&b.addRunArtifact(suite).step);
    test_step.dependOn(suite_step);

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zntp-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(fs_step);

    // The program for the systems that set their clock with it.
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const linux = b.addExecutable(.{ .name = b.fmt("zntp-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
            .strip = true,
        }) });
        test_step.dependOn(&b.addInstallArtifact(linux, .{ .dest_dir = .{ .override = .{ .custom = "linux" } } }).step);
    }
}
