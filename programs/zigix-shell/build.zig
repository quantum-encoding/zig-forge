const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;
    // macOS has no stable system calls; Linux and Zigix need no libc.
    const libc: ?bool = if (linux) null else true;

    const mod = b.addModule("zigix-shell", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = if (optimize == Optimize.ReleaseSmall) true else null,
    });
    exe_mod.addImport("zigix-shell", mod);
    const exe = b.addExecutable(.{ .name = "sh", .root_module = exe_mod });
    b.installArtifact(exe);

    const test_step = b.step("test", "Unit and script tests, fuzzing with fixed seeds, freestanding compile check");
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Scripts with results dash and bash agree on.
    const golden_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    golden_mod.addImport("zigix-shell", mod);
    const golden = b.addRunArtifact(b.addExecutable(.{ .name = "golden", .root_module = golden_mod }));
    golden.addArtifactArg(exe);
    golden.addFileArg(b.path("tests/goldens.txt"));
    golden.addFileArg(b.path("tests/cases.txt"));
    golden.addFileArg(b.path("tests/cases-bash.txt"));
    golden.addFileArg(b.path("tests/cases-own.txt"));
    test_step.dependOn(&golden.step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    fuzz_mod.addImport("zigix-shell", mod);
    const fuzz_options = b.addOptions();
    fuzz_options.addOption(u32, "scripts", b.option(u32, "fuzz", "Scripts for each of the fuzzer's seeds (1500)") orelse 1500);
    fuzz_options.addOption(u64, "seed", b.option(u64, "fuzz-seed", "Added to the fuzzer's seeds") orelse 0);
    fuzz_mod.addOptions("options", fuzz_options);
    const fuzz = b.addTest(.{ .root_module = fuzz_mod });
    test_step.dependOn(&b.addRunArtifact(fuzz).step);

    const edit_mod = b.createModule(.{
        .root_source_file = b.path("tests/edit.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    edit_mod.addImport("zigix-shell", mod);
    const editor = b.addRunArtifact(b.addTest(.{ .root_module = edit_mod }));
    test_step.dependOn(&editor.step);
    b.step("test-edit", "The line editor's tests alone").dependOn(&editor.step);

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zigix-shell-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        // An object nobody installs is not generated, only analysed in part.
        const keep = b.addInstallFile(obj.getEmittedBin(), b.fmt("obj/{s}.o", .{obj.name}));
        fs_step.dependOn(&keep.step);
    }
    test_step.dependOn(fs_step);
}
