const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;
    const root = b.path("src/root.zig");
    const core = b.addModule("zig_sat", .{ .root_source_file = root, .target = target, .optimize = optimize });

    inline for (.{ .{ "zsat", "src/main.zig" }, .{ "zsat-check", "src/check_main.zig" } }) |p| {
        const m = b.createModule(.{ .root_source_file = b.path(p[1]), .target = target, .optimize = optimize });
        m.addImport("sat", core);
        const exe = b.addExecutable(.{ .name = p[0], .root_module = m, .use_llvm = true, .use_lld = if (linux) true else null });
        b.installArtifact(exe);
    }

    // Guard pages show most where the compiler's own checks are off.
    const fuzz_mode = if (b.option(bool, "fuzz-unchecked", "Build the fuzzer without safety checks") orelse false) Optimize.ReleaseFast else Optimize.ReleaseSafe;
    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = fuzz_mode,
    }), .use_llvm = true, .use_lld = if (linux) true else null });
    fuzz.root_module.addImport("guard", b.createModule(.{ .root_source_file = b.path("../zig_zstd/tools/guard.zig"), .target = target, .optimize = fuzz_mode }));
    b.step("fuzz", "Build src/fuzz.zig").dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    const test_step = b.step("test", "Unit and anchor tests, the examples' too; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    // Checks stay on, and thousands of small formulas take no time.
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = Optimize.ReleaseSafe });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // Two uses, on the code of two other programs as it is.
    const examples = b.step("examples", "Build examples/");
    inline for (.{ .{ "versions", "zpkg" }, .{ "shadowed", "zfirewall" } }) |x| {
        const em = b.createModule(.{ .root_source_file = b.path("examples/" ++ x[0] ++ ".zig"), .target = target, .optimize = Optimize.ReleaseSafe });
        const other: std.Build.LazyPath = b.path("../" ++ x[1] ++ "/src/root.zig");
        em.addImport("sat", b.createModule(.{ .root_source_file = root, .target = target, .optimize = Optimize.ReleaseSafe }));
        em.addImport(x[1], b.createModule(.{ .root_source_file = other, .target = target, .optimize = Optimize.ReleaseSafe }));
        const exe = b.addExecutable(.{ .name = x[0], .root_module = em, .use_llvm = true, .use_lld = if (linux) true else null });
        examples.dependOn(&b.addInstallArtifact(exe, .{}).step);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = x[0], .root_module = em, .filters = filters, .use_llvm = true })).step);
    }

    // The core has to compile without an operating system: src/freestanding.zig uses all
    // of it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const o = b.addObject(.{ .name = b.fmt("zig_sat-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);
}
