const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The checks for overflow and bounds stay in: the guest is hostile.
    const optimize = b.option(Optimize, "optimize", "Default: ReleaseSafe") orelse Optimize.ReleaseSafe;

    const module = b.addModule("zig_vmm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit and hostile-guest tests; freestanding compile check");
    const llvm = b.option(bool, "llvm", "Compile the tests with LLVM (needed for --fuzz)") orelse false;
    const filters = b.option([]const []const u8, "filter", "Run only tests whose name contains this") orelse &.{};
    const unit = b.addTest(.{ .name = "zig_vmm", .use_llvm = if (llvm) true else null, .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const options = b.addOptions();
    options.addOption(usize, "fuzz_seeds", b.option(usize, "fuzz-seeds", "How many random drivers the tests try") orelse 200);
    unit.root_module.addOptions("options", options);
    const run_unit = b.addRunArtifact(unit);
    test_step.dependOn(&run_unit.step);
    b.step("unit", "Only the unit and hostile-guest tests").dependOn(&run_unit.step);

    // The device model compiles where there is no operating system.
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_vmm-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        _ = obj.getEmittedBin(); // without a user of the object, no code is generated
        test_step.dependOn(&obj.step);
    }

    // On a Mac, sign it before use: tools/sign.sh.
    const on_mac = target.result.os.tag == .macos and target.result.cpu.arch == .aarch64;
    if (on_mac or (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64)) {
        const exe = b.addExecutable(.{ .name = "zvmm", .root_module = b.createModule(.{
            .root_source_file = b.path(if (on_mac) "src/main_macos.zig" else "src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = if (on_mac) true else null,
        }) });
        b.installArtifact(exe);
        test_step.dependOn(&exe.step);
    }

    const print_fdt = b.addExecutable(.{ .name = "print-fdt", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/print_fdt.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_vmm", .module = module }},
    }) });
    b.step("print-fdt", "Write an arm64 machine's device tree to standard output").dependOn(&b.addRunArtifact(print_fdt).step);
}
