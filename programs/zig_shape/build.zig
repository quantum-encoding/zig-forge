const std = @import("std");

const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: freestanding-safe, no libc, no I/O, allocators passed in.
    _ = b.addModule("zig_shape", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, conformance and fuzz-seed tests; freestanding compile check");

    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // The Unicode conformance files run 880,000 cases: always built with the safety checks on
    // and the optimiser too, so `zig build test` stays quick in every mode.
    const safe = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    const unicode_mod = b.createModule(.{
        .root_source_file = b.path("src/unicode_tests.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    unicode_mod.addImport("zig_shape", safe);
    unicode_mod.addImport("unicode_vectors", b.createModule(.{ .root_source_file = b.path("testdata/unicode/vectors.zig") }));
    const unicode = b.addTest(.{ .name = "unicode", .root_module = unicode_mod });
    test_step.dependOn(&b.addRunArtifact(unicode).step);

    const fs_step = freestandingCheck(b);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// Compile the core for x86_64-freestanding and aarch64-freestanding, generating code.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_shape", core);
        const obj = b.addObject(.{ .name = b.fmt("zig_shape-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
