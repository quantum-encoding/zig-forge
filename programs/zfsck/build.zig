const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The reader, checker and formatter: no operating system, no libc; storage, memory and
    // time come from the caller.
    const mod = b.addModule("zfsck", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    for ([_][2][]const u8{ .{ "zfsck", "src/main_fsck.zig" }, .{ "zfsls", "src/main_ls.zig" }, .{ "zmkfs", "src/main_mkfs.zig" } }) |x| {
        const exe = b.addExecutable(.{ .name = x[0], .root_module = b.createModule(.{
            .root_source_file = b.path(x[1]),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zfsck", .module = mod }},
        }) });
        b.installArtifact(exe);
    }

    // For a system to run on its own root before it is writable. Linux system calls and no libc;
    // safety checks stay on, because stopping is better than going on wrong.
    const boot_step = b.step("boot", "Install zfsck-boot-x86_64 and zfsck-boot-aarch64, static");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const boot_target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .none });
        const Optimize = std.builtin.OptimizeMode;
        const boot_exe = b.addExecutable(.{
            .name = b.fmt("zfsck-boot-{s}", .{@tagName(arch)}),
            .use_llvm = true,
            .use_lld = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main_boot.zig"),
                .target = boot_target,
                .optimize = Optimize.ReleaseSafe,
                .strip = true,
                .single_threaded = true,
                .unwind_tables = .none,
                .imports = &.{.{ .name = "zfsck", .module = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                    .target = boot_target,
                    .optimize = Optimize.ReleaseSafe,
                    .strip = true,
                    .single_threaded = true,
                    .unwind_tables = .none,
                }) }},
            }),
        });
        boot_step.dependOn(&b.addInstallArtifact(boot_exe, .{}).step);
    }

    const test_step = b.step("test", "Unit tests, external vectors, golden images, fuzz seeds; freestanding compile check");
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);
    // What the mutation runner repeats: everything that names a rule, without the random part.
    // One program, so that each mutation costs one compile.
    const quick = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/quick.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zfsck", .module = mod }},
    }) });
    b.step("quick", "The golden image and injury tests only").dependOn(&b.addRunArtifact(quick).step);

    // Separate programs, so they run at the same time.
    for ([_][]const u8{ "src/tests.zig", "src/injuries.zig", "src/mkfs_test.zig", "src/repair_test.zig", "src/preserve_test.zig", "src/fast_test.zig", "src/quota_test.zig", "src/boot_test.zig", "src/rules_test.zig", "src/past_end_test.zig", "src/sweep_test.zig" }) |path| {
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zfsck", .module = mod }},
        }) });
        test_step.dependOn(&b.addRunArtifact(suite).step);
    }

    for ([_][]const u8{ "ext2", "ext3", "ext4", "ext4_plain" }) |fixture| {
        const options = b.addOptions();
        options.addOption([]const u8, "fixture", fixture);
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/hostile_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zfsck", .module = mod },
                .{ .name = "options", .module = options.createModule() },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(suite).step);
    }

    // Optimised but with every safety check: a panic is what it looks for.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = std.builtin.OptimizeMode.ReleaseSafe,
    });
    const fuzz = b.addExecutable(.{ .name = "zfsck-fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = std.builtin.OptimizeMode.ReleaseSafe,
        .imports = &.{.{ .name = "zfsck", .module = fuzz_mod }},
    }) });
    b.step("fuzz", "Install zfsck-fuzz: random damage to the fixtures, FIRST COUNT as arguments")
        .dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zfsck-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = std.builtin.OptimizeMode.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    test_step.dependOn(boot_step);
    b.getInstallStep().dependOn(fs_step);
}
