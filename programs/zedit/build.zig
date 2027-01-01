const std = @import("std");

const Optimize = std.builtin.OptimizeMode;

const suites = [_][]const u8{ "core_test", "regex_test", "search_test", "save_test", "syntax_test", "editor_test" };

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

    // The same for a program with files of its own to keep: also the system's, and pretend ones.
    _ = b.addModule("zedit", .{ .root_source_file = b.path("src/lib.zig"), .target = target, .optimize = optimize });

    // The terminal framework, compiled for the same target. Linux needs no libc.
    const libc: ?bool = if (target.result.os.tag == .linux) null else true;
    const tui = tuiModule(b, target, optimize, libc);
    const exe = zedit(b, target, optimize, libc, tui);
    b.installArtifact(exe);
    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    b.step("run", "Run zedit").dependOn(&run_exe.step);

    // Static binaries for Zigix images, and a macOS one, under zig-out/cross/.
    const cross_step = b.step("cross", "zedit for x86_64 and aarch64 Linux (static) and aarch64 macOS");
    const v26: std.Target.Query.OsVersion = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } };
    const triples = [_]struct { []const u8, std.Target.Query }{
        .{ "x86_64-linux-none", .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none } },
        .{ "aarch64-linux-none", .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .none } },
        .{ "aarch64-macos.26.0", .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = v26 } },
    };
    for (triples) |t| {
        const rt = b.resolveTargetQuery(t[1]);
        const l: ?bool = if (rt.result.os.tag == .linux) null else true;
        const x = zedit(b, rt, optimize, l, tuiModule(b, rt, optimize, l));
        // For images: no debug information, unless this is a debug build.
        x.root_module.strip = optimize != Optimize.Debug;
        const inst = b.addInstallArtifact(x, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{t[0]}) } } });
        cross_step.dependOn(&inst.step);
    }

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
        });
        suite.root_module.addImport("zig_tui", tui);
        const run = b.addRunArtifact(suite);
        unit_step.dependOn(&run.step);
        b.step(name, b.fmt("Only src/{s}.zig", .{name})).dependOn(&run.step);
    }

    // The same on the real file system: a child killed at each of its system calls.
    const crash_step = b.step("crash_test", "Kill a saving program at every system call (Linux)");
    const can_ptrace = target.result.os.tag == .linux and target.result.cpu.arch == b.graph.host.result.cpu.arch;
    if (can_ptrace) {
        const exes = [_][]const u8{ "crash_test", "crash_child" };
        var made: [2]*std.Build.Step.Compile = undefined;
        for (exes, &made) |name, *m| m.* = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        }) });
        const run = b.addRunArtifact(made[0]);
        run.addArtifactArg(made[1]);
        run.expectExitCode(0);
        crash_step.dependOn(&run.step);
        unit_step.dependOn(crash_step);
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

fn tuiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize, libc: ?bool) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("../zig_tui/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
}

fn zedit(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize, libc: ?bool, tui: *std.Build.Module) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    mod.addImport("zig_tui", tui);
    return b.addExecutable(.{ .name = "zedit", .root_module = mod });
}
