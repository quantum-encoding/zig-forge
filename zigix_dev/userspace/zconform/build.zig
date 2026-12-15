const std = @import("std");

/// zconform is an ordinary static Linux program (no libc): the same binary
/// runs on Linux, to record what Linux does, and on Zigix, to compare.
pub fn build(b: *std.Build) void {
    const arch = b.option(std.Target.Cpu.Arch, "arch", "Target architecture") orelse .x86_64;

    const target = b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .linux,
        .abi = .none,
    });

    const exe = b.addExecutable(.{
        .name = if (arch == .aarch64) "zconform-aarch64" else "zconform",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
        }),
        .use_lld = true,
        .use_llvm = true,
    });

    b.installArtifact(exe);
}
