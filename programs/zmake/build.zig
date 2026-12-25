const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system calls; Linux and Zigix need no libc.
    const libc: ?bool = if (target.result.os.tag == .linux) null else true;

    const mod = b.addModule("zmake", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });

    const exe = b.addExecutable(.{ .name = "zmake", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = if (optimize == Optimize.ReleaseSmall) true else null,
    }) });
    b.installArtifact(exe);

    const test_step = b.step("test", "Unit and makefile tests, fuzzing with fixed seeds, freestanding compile check");
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const golden_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    golden_mod.addImport("zmake", mod);
    const golden = b.addRunArtifact(b.addExecutable(.{ .name = "golden", .root_module = golden_mod }));
    golden.addArtifactArg(exe);
    golden.addFileArg(b.path("tests/goldens.txt"));
    const golden_step = b.step("golden", "Compare with the recorded answers of GNU make");
    golden_step.dependOn(&golden.step);
    test_step.dependOn(&golden.step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    fuzz_mod.addImport("zmake", mod);
    const fuzz_options = b.addOptions();
    fuzz_options.addOption(u32, "makefiles", b.option(u32, "fuzz", "Makefiles for each of the fuzzer's seeds (1500)") orelse 1500);
    fuzz_options.addOption(u64, "seed", b.option(u64, "fuzz-seed", "Added to the fuzzer's seeds") orelse 0);
    fuzz_options.addOption(bool, "verbose", b.option(bool, "fuzz-verbose", "Print every makefile before it runs") orelse false);
    fuzz_mod.addOptions("options", fuzz_options);
    const fuzz = b.addRunArtifact(b.addTest(.{ .root_module = fuzz_mod }));
    const fuzz_step = b.step("fuzz", "Run hostile makefiles");
    fuzz_step.dependOn(&fuzz.step);
    test_step.dependOn(&fuzz.step);

    // The core with no operating system under it.
    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zmake-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        // Emitting the object is what makes the compiler check all of it.
        const put = b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/zmake-{s}.o", .{@tagName(arch)}));
        fs_step.dependOn(&put.step);
    }
    test_step.dependOn(fs_step);
}
