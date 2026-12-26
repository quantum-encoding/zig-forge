const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library: no I/O, no clock.
    const mod = b.addModule("zig_mdns", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("dns", dnsModule(b, target, optimize));

    // The tool. Static and without libc on Linux.
    const exe = b.addExecutable(.{ .name = "zmdns", .root_module = exeModule(b, target, optimize) });
    b.installArtifact(exe);

    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zig_mdns", mod);
    suite_mod.addAnonymousImport("messages.txt", .{ .root_source_file = b.path("vectors/messages.txt") });
    const suite = b.addTest(.{ .root_module = suite_mod, .use_llvm = true, .use_lld = target.result.os.tag == .linux });
    const suite_step = b.step("suite", "Only the tests, without the compile checks (tools/mutate.py)");
    suite_step.dependOn(&b.addRunArtifact(suite).step);
    const test_step = b.step("test", "Vectors, simulated links, hostile input; freestanding compile check");
    test_step.dependOn(suite_step);

    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz.zig"), .target = target, .optimize = optimize });
    fuzz_mod.addImport("zig_mdns", mod);
    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = fuzz_mod });
    b.step("fuzz", "Build the fuzzer: fuzz SEEDS FIRST_SEED").dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    const read_mod = b.createModule(.{ .root_source_file = b.path("tools/read.zig"), .target = target, .optimize = optimize });
    read_mod.addImport("zig_mdns", mod);
    const read = b.addExecutable(.{ .name = "mdns-read", .root_module = read_mod });
    b.step("compare", "Build the program that tools/compare.py asks").dependOn(&b.addInstallArtifact(read, .{}).step);

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const fs_target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const fs_mod = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = fs_target,
            .optimize = Optimize.ReleaseSmall,
        });
        fs_mod.addImport("dns", dnsModule(b, fs_target, Optimize.ReleaseSmall));
        const obj = b.addObject(.{ .name = b.fmt("zig_mdns-{s}-freestanding", .{@tagName(arch)}), .root_module = fs_mod });
        fs_step.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(fs_step);

    // The tool on the systems it is for.
    const mac = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } } });
    const linux_arm = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .none });
    const linux_x86 = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none });
    for ([_]std.Build.ResolvedTarget{ mac, linux_arm, linux_x86 }) |t| {
        const tool = b.addExecutable(.{
            .name = b.fmt("zmdns-{s}-{s}", .{ @tagName(t.result.os.tag), @tagName(t.result.cpu.arch) }),
            .root_module = exeModule(b, t, Optimize.ReleaseSafe),
        });
        test_step.dependOn(&b.addInstallArtifact(tool, .{ .dest_dir = .{ .override = .{ .custom = "tools" } } }).step);
    }
}

fn exeModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    lib.addImport("dns", dnsModule(b, target, optimize));
    const m = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    m.addImport("zig_mdns", lib);
    return m;
}

/// The message types and parser of the DNS server.
fn dnsModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("../zig_dns_server/src/protocol/parser.zig"),
        .target = target,
        .optimize = optimize,
    });
}
