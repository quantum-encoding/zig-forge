const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The filter core: freestanding-safe, no libc, no allocation. Embedders import this.
    const mod = b.addModule("zfirewall", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, RFC, kernel-oracle, fuzz-seed and tool tests; freestanding compile check");
    // `zig build test --fuzz` needs LLVM's coverage counters: pass -Dllvm with it.
    const llvm = b.option(bool, "llvm", "Compile the tests with LLVM (needed for --fuzz)") orelse false;
    const filters = b.option([]const []const u8, "filter", "Run only tests whose name contains this") orelse &.{};
    const unit = b.addTest(.{ .name = "core", .use_llvm = if (llvm) true else null, .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Compile the core for freestanding targets, so an OS call or libc use fails the build.
    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zfirewall-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = std.builtin.OptimizeMode.ReleaseSmall,
            }),
        });
        _ = obj.getEmittedBin(); // without a user of the object, no code is generated
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);

    const exe = b.addExecutable(.{ .name = "zfw", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(exe);
    test_step.dependOn(&exe.step);

    // Development tool: replay a file of kernel verdicts (tools/oracle.py) of any size.
    const replay = b.addExecutable(.{ .name = "replay", .root_module = b.createModule(.{
        .root_source_file = b.path("src/replay_main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.step("replay", "Build zig-out/bin/replay").dependOn(&b.addInstallArtifact(replay, .{}).step);
    _ = mod;
}
