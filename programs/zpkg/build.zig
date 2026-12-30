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
        const exe = b.addExecutable(.{ .name = p[0], .root_module = program(b, p[1], core, target, optimize), .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
        const install = b.addInstallArtifact(exe, .{});
        b.step(p[0], b.fmt("Build {s}", .{p[0]})).dependOn(&install.step);
        if (p[2]) b.getInstallStep().dependOn(&install.step);
    }

    const judge = b.addExecutable(.{ .name = "judge", .root_module = b.createModule(.{ .root_source_file = b.path("src/judge.zig"), .target = target, .optimize = Optimize.ReleaseSafe }), .use_llvm = true });
    b.step("judge", "Build the program tools/differential.py asks").dependOn(&b.addInstallArtifact(judge, .{}).step);

    // PID 1 on Zigix: Linux system calls, nothing else.
    if (target.result.os.tag == .linux) {
        const m = b.createModule(.{ .root_source_file = b.path("src/init.zig"), .target = target, .optimize = optimize });
        m.addImport("zpkg", core);
        const exe = b.addExecutable(.{ .name = "zpkg-init", .root_module = m, .use_llvm = true, .use_lld = true });
        exe.entry = .{ .symbol_name = "zpkg_init_start" };
        const install = b.addInstallArtifact(exe, .{});
        b.step("zpkg-init", "Build zpkg-init").dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }

    const test_step = b.step("test", "Unit, anchor, power-cut and fuzz-seed tests; freestanding compile check");
    // One program for each, so that they are built and run side by side.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    for ([_]struct { []const u8, std.builtin.OptimizeMode }{
        .{ "anchor_tests", optimize },
        .{ "client_tests", optimize },
        .{ "boot_tests", optimize },
        .{ "edge_tests", optimize },
        .{ "rule_tests", optimize },
        .{ "offline_tests", optimize },
        .{ "room_tests", optimize },
        .{ "free_tests", optimize },
        .{ "attack_tests", optimize },
        .{ "due_tests", optimize },
        .{ "trial", optimize },
        .{ "sound", optimize },
        // These replay whole installations thousands of times. ReleaseSafe keeps every check.
        .{ "power_tests", Optimize.ReleaseSafe },
        .{ "fuzz", Optimize.ReleaseSafe },
        .{ "walk", Optimize.ReleaseSafe },
    }) |suite| {
        const name, const mode = suite;
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = mode });
        m.addAnonymousImport("testdata", .{ .root_source_file = b.path("tests/data.zig") });
        const t = b.addTest(.{ .name = name, .root_module = m, .filters = test_filters, .use_llvm = true });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Only src/{s}.zig", .{name})).dependOn(&run.step);
    }

    for ([_][2][]const u8{ .{ "fuzz", "Fuzz the parsers: -- SECONDS [SEED]" }, .{ "walk", "Random lives of a machine, with faults: -- SECONDS [SEED]" } }) |p| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{p[0]})), .target = target, .optimize = Optimize.ReleaseSafe });
        m.addAnonymousImport("testdata", .{ .root_source_file = b.path("tests/data.zig") });
        const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("zpkg-{s}", .{p[0]}), .root_module = m, .use_llvm = true }));
        if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
        b.step(p[0], p[1]).dependOn(&run.step);
    }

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
