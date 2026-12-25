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

    // The TLS 1.3 client that establishes NTS keys. Only the program needs it.
    const exe_tls = tlsModule(b, target, optimize);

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
    exe.root_module.addImport("zig_tls", exe_tls);
    b.installArtifact(exe);

    const probe = b.addExecutable(.{ .name = "nts-probe", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/nts_probe.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    probe.root_module.addImport("zntp", mod);
    b.step("nts-probe", "Build the helper of tools/chrony_nts.py").dependOn(&b.addInstallArtifact(probe, .{}).step);

    const ke_probe = b.addExecutable(.{ .name = "ke-probe", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/ke_probe.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    ke_probe.root_module.addImport("zig_tls", exe_tls);
    const ke_only = b.createModule(.{ .root_source_file = b.path("src/ke.zig"), .target = target, .optimize = optimize });
    ke_only.addImport("zig_tls", exe_tls);
    ke_probe.root_module.addImport("ke", ke_only);
    b.step("ke-probe", "Build the helper of tools/chrony_nts_query.py").dependOn(&b.addInstallArtifact(ke_probe, .{}).step);

    const fuzz_probe = b.addExecutable(.{ .name = "fuzz-probe", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/fuzz_probe.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const network = b.createModule(.{ .root_source_file = b.path("src/sim.zig"), .target = target, .optimize = optimize });
    network.addImport("zntp", mod);
    fuzz_probe.root_module.addImport("zntp", mod);
    fuzz_probe.root_module.addImport("sim", network);
    b.step("fuzz-probe", "Build the helper of tools/fuzz_model.py").dependOn(&b.addInstallArtifact(fuzz_probe, .{}).step);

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

    // Key establishment against zig_tls's own server. Safe rather than debug: big numbers.
    const ke_mod = b.createModule(.{
        .root_source_file = b.path("src/ke_test.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    ke_mod.addImport("zig_tls", tlsModule(b, target, Optimize.ReleaseSafe));
    ke_mod.addAnonymousImport("test_keys", .{ .root_source_file = b.path("../zig_tls/src/test_keys.zig") });
    ke_mod.addAnonymousImport("test_chains", .{ .root_source_file = b.path("../zig_tls/src/test_chains.zig") });
    const ke_step = b.step("ke", "Only the key establishment tests (tools/mutate.py)");
    ke_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "ke", .root_module = ke_mod, .use_llvm = true, .use_lld = target.result.os.tag == .linux })).step);
    test_step.dependOn(ke_step);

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
        linux.root_module.addImport("zig_tls", tlsModule(b, linux.root_module.resolved_target.?, Optimize.ReleaseSmall));
        test_step.dependOn(&b.addInstallArtifact(linux, .{ .dest_dir = .{ .override = .{ .custom = "linux" } } }).step);
    }
}

fn tlsModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("../zig_tls/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
