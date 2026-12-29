const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Freestanding-safe: no libc, no OS calls. The embedder supplies the memory.
    _ = b.addModule("zig_acpi", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Reads table files; touches no hardware.
    const exe = b.addExecutable(.{ .name = "acpi", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(exe);

    const test_step = b.step("test", "Every suite; freestanding check");
    for ([_][]const u8{ "load", "run", "resource", "hostile" }) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/test_{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        for ([_][]const u8{ "kinds", "run", "start", "touchpad", "qemu-q35-dsdt", "qemu-pc-dsdt", "qemu-virt-dsdt", "qemu-virt-ssdt" }) |t|
            mod.addAnonymousImport(t, .{ .root_source_file = b.path(b.fmt("tables/{s}.aml", .{t})) });
        const run = b.addRunArtifact(b.addTest(.{ .name = name, .root_module = mod }));
        test_step.dependOn(&run.step);
        b.step(b.fmt("test-{s}", .{name}), "Only this suite").dependOn(&run.step);
    }

    const fs_step = b.step("freestanding", "Compile the library for x86_64 and aarch64 freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_acpi-{s}", .{@tagName(arch)}),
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
