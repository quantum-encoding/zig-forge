const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;

    // The core: no operating system, no libc.
    const core = b.addModule("zig_bittorrent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "zbt", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }), .use_llvm = true, .use_lld = if (linux) true else null });
    exe.root_module.addImport("zig_bittorrent", core);
    b.installArtifact(exe);

    const test_step = b.step("test", "Vectors, hostile input, stored files; freestanding compile check");
    const suite = b.step("suite", "Only the tests, without the compile checks (tools/mutate.py)");
    test_step.dependOn(suite);
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    for ([_][]const u8{ "core_tests", "store_tests" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = optimize });
        m.addImport("zig_bittorrent", core);
        m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/vectors.zig") });
        const t = b.addTest(.{ .name = name, .root_module = m, .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null });
        suite.dependOn(&b.addRunArtifact(t).step);
    }

    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_bittorrent", b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall }));
        const obj = b.addObject(.{ .name = b.fmt("zig_bittorrent-{t}-freestanding", .{arch}), .root_module = m });
        // Installed, so that code is generated and not only analysed.
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("check/zig_bittorrent-{t}.o", .{arch})).step);
    }
    test_step.dependOn(freestanding);
}
