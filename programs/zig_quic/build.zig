const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The protocol core: no sockets, no clock, no libc. The caller passes datagrams, times,
    // randomness and an allocator in (README.md, "Using it").
    const mod = b.addModule("zig_quic", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, vector, hostile-input and fuzz-seed tests; freestanding compile check");
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zig_quic", mod);
    suite_mod.addAnonymousImport("rfc9001_appendix_a", .{ .root_source_file = b.path("testdata/rfc9001_appendix_a.txt") });
    const suite = b.addTest(.{ .root_module = suite_mod });
    test_step.dependOn(&b.addRunArtifact(suite).step);

    const fs_step = freestandingCheck(b);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// Compile the core for freestanding targets, so an OS call or libc use in it fails the build.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const m = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = std.builtin.OptimizeMode.ReleaseSmall,
        });
        const obj = b.addObject(.{ .name = b.fmt("zig_quic-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
