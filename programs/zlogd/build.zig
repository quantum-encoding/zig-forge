const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: freestanding-safe, no libc, no allocation. Storage, clock and randomness come
    // from the caller.
    _ = b.addModule("zlog", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, vector, crash and fuzz tests; freestanding compile check");
    // One binary per file, so the slow ones run side by side. ReleaseSafe keeps every safety
    // check and makes the crash tests several times faster than Debug.
    const test_optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    const test_core = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    for ([_][]const u8{ "log_test", "crash_test", "std_storage_test" }) |name| {
        const m = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = test_optimize,
        });
        m.addImport("zlog", test_core);
        const t = b.addTest(.{ .name = name, .root_module = m, .use_llvm = true, .use_lld = target.result.os.tag == .linux });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // An OS call, libc or std.fs use in the core fails here.
    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{ .name = b.fmt("zlog-{s}-freestanding", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
}
