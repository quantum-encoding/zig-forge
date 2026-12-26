const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;

    const mod = b.addModule("zig_fs_image", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    depend(b, mod);
    const exe = b.addExecutable(.{ .name = "zfsimg", .use_llvm = true, .use_lld = if (linux) true else null, .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_fs_image", .module = mod }},
    }) });
    b.installArtifact(exe);

    // Every power cut is looked at, which needs an optimised build. The checks stay on.
    const test_step = b.step("test", "Unit tests, vectors, power cuts; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const checked = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    depend(b, checked);
    const tests = b.addTest(.{ .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null, .root_module = checked });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const cli_tests = b.addTest(.{ .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null, .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);

    // Programs for testing: fs-cuts writes disks for tools/anchors.py.
    const inner = b.createModule(.{ .root_source_file = b.path("src/testing.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    depend(b, inner);
    for ([_][2][]const u8{ .{ "fs-cuts", "tools/cuts.zig" }, .{ "fs-fuzz", "tools/fuzz.zig" } }) |x| {
        const tool = b.addExecutable(.{ .name = x[0], .use_llvm = true, .use_lld = if (linux) true else null, .root_module = b.createModule(.{
            .root_source_file = b.path(x[1]),
            .target = target,
            .optimize = Optimize.ReleaseSafe,
            .imports = &.{.{ .name = "inner", .module = inner }},
        }) });
        b.step(x[0], b.fmt("Install {s}", .{x[1]})).dependOn(&b.addInstallArtifact(tool, .{}).step);
    }

    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const m = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        });
        depend(b, m);
        const o = b.addObject(.{ .name = b.fmt("zig_fs_image-{s}", .{@tagName(arch)}), .root_module = m });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);
}

/// What unpacks the blocks of SquashFS.
fn depend(b: *std.Build, m: *std.Build.Module) void {
    m.addAnonymousImport("zig_inflate", .{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });
    m.addAnonymousImport("zig_zstd", .{ .root_source_file = b.path("../zig_zstd/src/root.zig") });
}
