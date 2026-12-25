const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Containers, headers and decoding: freestanding-safe, allocators passed in, no I/O.
    const mod = b.addModule("zig_video", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "zvideo", .root_module = consumer(b, "src/main.zig", mod, target, optimize) });
    b.installArtifact(exe);

    const test_step = b.step("test", "Unit, conformance-vector and damaged-stream tests; freestanding compile check");

    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // The vectors decode through the module as a consumer sees it, in ReleaseSafe: every safety
    // check stays on, and the suite finishes in seconds.
    const safe_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    const suite_mod = consumer(b, "src/tests.zig", safe_mod, target, Optimize.ReleaseSafe);
    const suite = b.addTest(.{ .name = "suite", .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path(".")); // the tests open testdata/
    test_step.dependOn(&run_suite.step);

    const state = b.addTest(.{ .name = "state", .root_module = consumer(b, "src/state_tests.zig", safe_mod, target, Optimize.ReleaseSafe) });
    const run_state = b.addRunArtifact(state);
    run_state.setCwd(b.path("."));
    test_step.dependOn(&run_state.step);
    b.step("test-state", "Only what the decoder keeps between frames").dependOn(&run_state.step);

    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = consumer(b, "src/fuzz.zig", safe_mod, target, Optimize.ReleaseSafe) });
    const fuzz_step = b.step("fuzz", "Install the fuzzer (always ReleaseSafe): zig-out/bin/fuzz SECONDS SEED DIR...");
    fuzz_step.dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    // An OS call, libc or std.fs use in the core fails here.
    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_video-{s}-freestanding", .{@tagName(arch)}),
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

fn consumer(b: *std.Build, root: []const u8, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addImport("zig_video", mod);
    return m;
}
