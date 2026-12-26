const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Zig's own ELF linker does not take the startup files of current distributions.
    const llvm_linker: ?bool = if (target.result.os.tag == .linux) true else null;

    const core = b.addModule("zdbg", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    depend(b, core);

    // The tracer needs ptrace, and the registers of a processor that the library knows.
    const traces = target.result.os.tag == .linux and (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64);
    for (@as([]const []const u8, if (traces) &.{ "zsym", "ztrace", "zdbg" } else &.{"zsym"})) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = optimize });
        m.addImport("zdbg", core);
        const exe = b.addExecutable(.{ .name = name, .root_module = m, .use_llvm = true, .use_lld = llvm_linker });
        // Zig's startup code raises the stack limit to this, and what is traced inherits it.
        // Below any usual limit, it changes nothing.
        if (traces) exe.stack_size = 1 << 20;
        b.installArtifact(exe);
    }

    const guard = b.path("../zig_zstd/tools/guard.zig");
    const exercise = b.createModule(.{ .root_source_file = b.path("tools/exercise.zig"), .target = target, .optimize = optimize });
    exercise.addImport("zdbg", core);
    inline for (.{ "rows", "fuzz" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path("tools/" ++ name ++ ".zig"), .target = target, .optimize = optimize, .link_libc = true });
        m.addImport("zdbg", core);
        m.addImport("exercise", exercise);
        m.addAnonymousImport("guard", .{ .root_source_file = guard });
        const exe = b.addExecutable(.{ .name = name, .root_module = m, .use_llvm = true, .use_lld = llvm_linker });
        b.step(name, "Build tools/" ++ name).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const checked = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    depend(b, checked);
    const tool = b.createModule(.{ .root_source_file = b.path("src/files.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    tool.addImport("zdbg", checked);
    const anchors = b.createModule(.{ .root_source_file = b.path("tests/anchors.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    anchors.addImport("zdbg", checked);
    const checked_exercise = b.createModule(.{ .root_source_file = b.path("tools/exercise.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    checked_exercise.addImport("zdbg", checked);
    anchors.addImport("exercise", checked_exercise);
    anchors.addAnonymousImport("guard", .{ .root_source_file = guard });
    anchors.addAnonymousImport("data", .{ .root_source_file = b.path("tests/data/data.zig") });
    const live = b.createModule(.{ .root_source_file = b.path("src/tracer.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    live.addImport("zdbg", checked);
    for ([_]*std.Build.Module{ checked, tool, anchors, live }) |m| {
        if (m == live and !traces) continue;
        const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = llvm_linker });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // The library has to compile without an operating system.
    const bare = b.step("freestanding", "Compile the library without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const m = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        });
        depend(b, m);
        const o = b.addObject(.{ .name = b.fmt("zdbg-{s}", .{@tagName(arch)}), .root_module = m });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);
}

fn depend(b: *std.Build, m: *std.Build.Module) void {
    m.addAnonymousImport("zig_inflate", .{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });
    m.addAnonymousImport("zig_zstd", .{ .root_source_file = b.path("../zig_zstd/src/root.zig") });
}
