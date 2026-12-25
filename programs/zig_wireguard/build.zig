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

    // The tunnel program. Linux only: raw system calls, no libc.
    if (target.result.os.tag == .linux) {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path("src/linux/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        exe_mod.addImport("zig_wireguard", mod);
        b.installArtifact(b.addExecutable(.{ .name = "zwg", .root_module = exe_mod }));
    }

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("zig_noise", noise);
    test_mod.addAnonymousImport("wireguard-go.json", .{ .root_source_file = b.path("vectors/wireguard-go.json") });

    const test_step = b.step("test", "wireguard-go sessions and test tables, simulated networks, hostile input, fuzz corpus; freestanding compile check");
    // Zig's fuzzer needs coverage counters, which the self-hosted Debug backend does not emit.
    const llvm = b.option(bool, "llvm", "Build the tests with LLVM; needed for --fuzz on x86_64 Linux");
    const filter = b.option([]const []const u8, "test-filter", "Run only the tests whose name contains this") orelse &.{};
    const unit_step = b.step("unit", "The tests alone, without the freestanding compile check");
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod, .use_llvm = llvm, .filters = filter })).step);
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
