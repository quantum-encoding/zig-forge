const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Freestanding-safe: no OS calls, no libc, no allocator.
    _ = b.addModule("zig_noise", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addAnonymousImport("cacophony.json", .{ .root_source_file = b.path("vectors/cacophony.json") });
    test_mod.addAnonymousImport("snow.json", .{ .root_source_file = b.path("vectors/snow.json") });

    const test_step = b.step("test", "Published vectors, hostile input, fuzz corpus; freestanding compile check");
    // Zig's fuzzer needs coverage counters, which the self-hosted Debug backend does not emit.
    const llvm = b.option(bool, "llvm", "Build the tests with LLVM; needed for --fuzz on x86_64 Linux");
    const filter = b.option([]const []const u8, "test-filter", "Run only the tests whose name contains this") orelse &.{};
    const unit_step = b.step("unit", "The tests alone, without the freestanding compile check");
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod, .use_llvm = llvm, .filters = filter })).step);
    test_step.dependOn(unit_step);

    const fs_step = b.step("freestanding", "Compile the library for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_noise-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = std.builtin.OptimizeMode.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}
