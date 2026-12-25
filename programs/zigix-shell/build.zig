const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;
    // macOS has no stable system calls; Linux and Zigix need no libc.
    const libc: ?bool = if (linux) null else true;

    const mod = b.addModule("zigix-shell", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = if (optimize == Optimize.ReleaseSmall) true else null,
    });
    exe_mod.addImport("zigix-shell", mod);
    const exe = b.addExecutable(.{ .name = "sh", .root_module = exe_mod });
    b.installArtifact(exe);

    const test_step = b.step("test", "Unit and script tests, fuzzing with fixed seeds, freestanding compile check");
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zigix-shell-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        // An object nobody installs is not generated, only analysed in part.
        const keep = b.addInstallFile(obj.getEmittedBin(), b.fmt("obj/{s}.o", .{obj.name}));
        fs_step.dependOn(&keep.step);
    }
    test_step.dependOn(fs_step);
}
