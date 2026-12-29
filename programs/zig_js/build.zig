const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // -Dllvm=false builds several times faster on x86_64. On aarch64 Zig 0.17.0's own backend does not
    // finish compiling this engine and takes memory until the machine has none left.
    const llvm = b.option(bool, "llvm", "Use LLVM and LLD (default true; false on x86_64 only)") orelse true;
    if (!llvm and target.result.cpu.arch == .aarch64)
        std.process.fatal("-Dllvm=false is not supported on aarch64: Zig's own backend runs out of memory on zig_js", .{});
    const lld = llvm and target.result.ofmt == .elf;

    // The engine: freestanding-safe, no libc. Allocator, clock, randomness and module loading
    // are the embedder's.
    const mod = b.addModule("zig_js", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const run_mod = b.createModule(.{ .root_source_file = b.path("tools/run.zig"), .target = target, .optimize = optimize });
    run_mod.addImport("zig_js", mod);
    const run = b.addExecutable(.{ .name = "zig-js-run", .root_module = run_mod, .use_llvm = llvm, .use_lld = lld });
    b.installArtifact(run);

    const worker_mod = b.createModule(.{ .root_source_file = b.path("tools/test262_worker.zig"), .target = target, .optimize = optimize });
    worker_mod.addImport("zig_js", mod);
    const worker = b.addInstallArtifact(b.addExecutable(.{ .name = "test262-worker", .root_module = worker_mod, .use_llvm = llvm, .use_lld = lld }), .{});
    b.getInstallStep().dependOn(&worker.step);
    b.step("worker", "Build only the test262 worker (tools/test262.py drives it)").dependOn(&worker.step);

    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("tools/fuzz.zig"), .target = target, .optimize = optimize });
    fuzz_mod.addImport("zig_js", mod);
    const fuzz = b.addInstallArtifact(b.addExecutable(.{ .name = "zig-js-fuzz", .root_module = fuzz_mod, .use_llvm = llvm, .use_lld = lld }), .{});
    b.step("fuzz", "Build the mutational fuzzer").dependOn(&fuzz.step);

    const cost_mod = b.createModule(.{ .root_source_file = b.path("tools/cost.zig"), .target = target, .optimize = optimize });
    cost_mod.addImport("zig_js", mod);
    const cost = b.addInstallArtifact(b.addExecutable(.{ .name = "zig-js-cost", .root_module = cost_mod, .use_llvm = llvm, .use_lld = lld }), .{});
    b.step("cost", "Build the tool that times hostile scripts under a fixed budget").dependOn(&cost.step);

    const unit = b.addTest(.{ .root_module = mod, .use_llvm = llvm, .use_lld = lld });
    const test_step = b.step("test", "Unit and containment tests; compiles the tools and the freestanding engine");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    for ([_]*std.Build.Step.Compile{ run, worker.artifact, fuzz.artifact, cost.artifact }) |tool| test_step.dependOn(&tool.step);

    // The engine must not touch an operating system: compile it where there is none.
    const free = b.step("freestanding", "Compile the engine for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const m = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = std.builtin.OptimizeMode.ReleaseSmall,
        });
        free.dependOn(&b.addObject(.{ .name = b.fmt("zig_js-{s}", .{@tagName(arch)}), .root_module = m }).step);
    }
    test_step.dependOn(free);
}
