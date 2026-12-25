const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The stack: freestanding-safe, no libc, no OS calls. The embedder supplies DMA memory, a
    // clock and MMIO (src/platform.zig) and an allocator.
    _ = b.addModule("zig_usb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Vectors, simulated devices and controllers, hostile input; freestanding check");
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addAnonymousImport("descriptor_vectors", .{ .root_source_file = b.path("vectors/descriptors.txt") });
    const filters = b.option([]const []const u8, "test-filter", "Only tests whose name contains this") orelse &.{};
    const tests = b.addTest(.{ .root_module = test_mod, .filters = filters });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Compile everything reachable from the public API without an OS under it.
    const fs_step = b.step("freestanding", "Compile the stack for x86_64, aarch64 and riscv64 freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_usb-{s}", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}
