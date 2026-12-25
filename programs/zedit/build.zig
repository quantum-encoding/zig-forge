const std = @import("std");

const Optimize = std.builtin.OptimizeMode;

const suites = [_][]const u8{ "core_test", "regex_test", "search_test" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: text, history, search, highlighting, the save and recovery protocols. No OS
    // calls, no libc; the embedder passes allocators and a file system in.
    _ = b.addModule("zedit_core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Every suite, and the freestanding compile check");
    const unit_step = b.step("unit", "Every suite, without the freestanding compile check");
    test_step.dependOn(unit_step);
    // One binary each, so they build and run side by side.
    for (suites) |name| {
        const suite = b.addTest(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
            // Debug builds that link libc need LLVM and LLD on current glibc (CLAUDE.md).
            .use_llvm = if (target.result.os.tag == .linux) true else null,
            .use_lld = if (target.result.os.tag == .linux) true else null,
        });
        unit_step.dependOn(&b.addRunArtifact(suite).step);
    }

    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zedit-core-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
}
