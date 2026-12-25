//! mount, and what it shares with umount as modules. Links no libc on Linux.
const std = @import("std");

const tool = "zmount";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    // The part that needs no operating system.
    const mnt = b.addModule("mnt", .{
        .root_source_file = b.path("src/mnt.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const core = b.createModule(.{
        .root_source_file = b.path("../lib/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
    });
    const kernel = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "mnt", .module = mnt } },
    });
    const exe = b.addExecutable(.{
        .name = tool,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = libc,
            .strip = strip,
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "mnt", .module = mnt }, .{ .name = "kernel", .module = kernel } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const step = b.step("test", "Run the tests that need no other program");
    // LLVM, as the fuzzer sees what is reached only in its code.
    const unit = b.addTest(.{ .use_llvm = true, .root_module = b.createModule(.{
        .root_source_file = b.path("src/mnt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    }) });
    step.dependOn(&b.addRunArtifact(unit).step);
    // It must keep building where there is no operating system.
    const free = b.addObject(.{ .name = "mnt-freestanding", .root_module = b.createModule(.{
        .root_source_file = b.path("src/freestanding.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = target.result.cpu.arch, .os_tag = .freestanding }),
        .optimize = std.builtin.OptimizeMode.ReleaseSmall,
    }) });
    step.dependOn(&free.step);

    // util-linux against this program, in a mount namespace of its own.
    const anchors = b.step("anchors", "Compare with mount of util-linux; needs python3 and user namespaces");
    const c = b.addSystemCommand(&.{ "python3", "-I" });
    c.addFileArg(b.path("test/anchors.py"));
    c.addArtifactArg(exe);
    c.has_side_effects = true;
    anchors.dependOn(&c.step);
}
