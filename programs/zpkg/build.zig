const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: no operating system, no libc.
    const core = b.addModule("zpkg", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    for ([_]struct { []const u8, []const u8, bool }{
        .{ "zpkg", "src/main.zig", true },
        .{ "zpkg-repo", "src/repo_main.zig", true },
        // Only the conformance suite uses it: `zig build tuf-client`.
        .{ "tuf-client", "src/tuf_client.zig", false },
    }) |p| {
        const exe = b.addExecutable(.{ .name = p[0], .root_module = program(b, p[1], core, target, optimize), .use_llvm = true });
        const install = b.addInstallArtifact(exe, .{});
        b.step(p[0], b.fmt("Build {s}", .{p[0]})).dependOn(&install.step);
        if (p[2]) b.getInstallStep().dependOn(&install.step);
    }

    const test_step = b.step("test", "Unit, anchor, power-cut and fuzz-seed tests; freestanding compile check");
    const tests = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize });
    tests.addAnonymousImport("testdata", .{ .root_source_file = b.path("tests/data.zig") });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tests, .use_llvm = true })).step);

    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const free = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zpkg", free);
        const obj = b.addObject(.{ .name = b.fmt("zpkg-{t}-freestanding", .{arch}), .root_module = m });
        // Installed, so that code is generated and not only analysed.
        test_step.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("check/zpkg-{t}.o", .{arch})).step);
    }
}

fn program(b: *std.Build, root: []const u8, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addImport("zpkg", core);
    const http = b.createModule(.{ .root_source_file = b.path("../http_sentinel/src/lib.zig"), .target = target, .optimize = optimize });
    http.addAnonymousImport("zig_inflate", .{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });
    m.addImport("http-sentinel", http);
    return m;
}
