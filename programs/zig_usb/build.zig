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
    const filters = b.option([]const []const u8, "test-filter", "Only tests whose name contains this") orelse &.{};
    // One binary per file, so they run side by side.
    for ([_][]const u8{ "descriptor", "core", "hid", "storage", "xhci", "xhci_disk" }) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/test_{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        mod.addAnonymousImport("descriptor_vectors", .{ .root_source_file = b.path("vectors/descriptors.txt") });
        mod.addAnonymousImport("hid_vectors", .{ .root_source_file = b.path("vectors/hid.txt") });
        const tests = b.addTest(.{ .name = name, .root_module = mod, .filters = filters });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // The recordings carry no licence, so they are not in the repository: tools/hid_vectors.py
    // makes the file from a checkout (see vectors/README.md).
    const recordings = b.step("recordings", "Check HID decoding against hid-devices recordings (-Drecordings=FILE)");
    const check = b.addExecutable(.{ .name = "recordings", .root_module = b.createModule(.{
        .root_source_file = b.path("src/check_recordings.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    }) });
    const run_check = b.addRunArtifact(check);
    if (b.option([]const u8, "recordings", "File made by tools/hid_vectors.py recordings")) |path| run_check.addArg(path);
    run_check.has_side_effects = true;
    recordings.dependOn(&run_check.step);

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
