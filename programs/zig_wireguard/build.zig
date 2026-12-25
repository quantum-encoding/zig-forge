const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Freestanding-safe: no OS calls, no libc; allocator, clocks and randomness are passed in.
    const noise = b.dependency("zig_noise", .{ .target = target, .optimize = optimize }).module("zig_noise");
    const mod = b.addModule("zig_wireguard", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zig_noise", noise);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("zig_noise", noise);
    test_mod.addAnonymousImport("wireguard-go.json", .{ .root_source_file = b.path("vectors/wireguard-go.json") });

    const test_step = b.step("test", "wireguard-go sessions and test tables, simulated networks, hostile input, fuzz corpus; freestanding compile check");
    const unit_step = b.step("unit", "The tests alone, without the freestanding compile check");
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod })).step);
    test_step.dependOn(unit_step);

    const fs_step = b.step("freestanding", "Compile the library for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const fs_target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const small = std.builtin.OptimizeMode.ReleaseSmall;
        const obj = b.addObject(.{
            .name = b.fmt("zig_wireguard-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = fs_target,
                .optimize = small,
            }),
        });
        obj.root_module.addImport("zig_noise", b.dependency("zig_noise", .{ .target = fs_target, .optimize = small }).module("zig_noise"));
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}
