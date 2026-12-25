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

    const test_step = b.step("test", "Vectors, simulated networks, hostile input; freestanding compile check");
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zntp", mod);
    suite_mod.addAnonymousImport("chrony.txt", .{ .root_source_file = b.path("vectors/chrony.txt") });
    const suite = b.addTest(.{ .root_module = suite_mod, .use_llvm = true, .use_lld = target.result.os.tag == .linux });
    test_step.dependOn(&b.addRunArtifact(suite).step);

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
}
