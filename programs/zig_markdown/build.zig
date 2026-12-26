const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const lld: ?bool = if (target.result.os.tag == .linux) true else null;
    const core = b.addModule("zig_markdown", .{ .root_source_file = root, .target = target, .optimize = optimize });

    const test_step = b.step("test", "Unit and recorded tests, limits; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const guard = b.createModule(.{ .root_source_file = b.path("../zig_zstd/tools/guard.zig"), .target = target, .optimize = optimize });
    const check = b.createModule(.{ .root_source_file = b.path("tools/check.zig"), .target = target, .optimize = optimize });
    check.addImport("markdown", core);
    const m = b.createModule(.{ .root_source_file = b.path("tests/tests.zig"), .target = target, .optimize = optimize });
    m.addImport("markdown", core);
    m.addImport("check", check);
    m.addImport("guard", guard);
    for ([_]*std.Build.Module{ core, m }) |x| {
        const t = b.addTest(.{ .root_module = x, .filters = filters, .use_llvm = true, .use_lld = lld });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // The core has to compile without an operating system: src/freestanding.zig uses all of
    // it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const o = b.addObject(.{ .name = b.fmt("zig_markdown-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    inline for (.{ "spec", "batch", "scaling", "fuzz" }) |name| {
        const tool = b.createModule(.{ .root_source_file = b.path("tools/" ++ name ++ ".zig"), .target = target, .optimize = optimize });
        tool.addImport("markdown", core);
        if (comptime std.mem.eql(u8, name, "fuzz")) tool.addImport("guard", guard);
        const exe = b.addExecutable(.{ .name = name, .root_module = tool, .use_llvm = true, .use_lld = lld });
        b.step(name, "Build tools/" ++ name ++ ".zig").dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("markdown", core);
    const exe = b.addExecutable(.{ .name = "zmarkdown", .root_module = cli, .use_llvm = true, .use_lld = lld });
    b.installArtifact(exe);

    // The program has to refuse a value that it does not know, not go on without it.
    for ([_]struct { []const u8, u8 }{
        .{ "--raw-html=sanitise", 2 }, .{ "--color=x", 2 },     .{ "--width=65536", 2 }, .{ "--width=", 2 }, .{ "--html=x", 2 },
        .{ "--raw-html=sanitize", 0 }, .{ "--color=never", 0 }, .{ "--width=65535", 0 }, .{ "--help", 0 },
    }) |x| {
        const run = b.addRunArtifact(exe);
        run.addArg(x[0]);
        run.setStdIn(.{ .bytes = "a\n" });
        run.expectExitCode(x[1]);
        test_step.dependOn(&run.step);
    }
}
