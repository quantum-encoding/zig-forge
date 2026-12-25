const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: no OS calls, no libc. The caller supplies memory, storage and randomness.
    const mod = b.addModule("zig_luks", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, vector, cryptsetup-fixture and hostile-input tests; freestanding compile check");
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // The rest of the suite sees the module as a consumer does. One binary per file, so that the
    // build runs them side by side.
    for ([_][]const u8{ "vectors", "open", "hostile", "rules", "update", "crash", "sector" }) |name| {
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        suite_mod.addImport("zig_luks", mod);
        const suite = b.addTest(.{ .name = name, .root_module = suite_mod });
        const run = b.addRunArtifact(suite);
        test_step.dependOn(&run.step);
        if (std.mem.eql(u8, name, "hostile")) {
            // Apart from `test`, so that --fuzz instruments and runs only this.
            const fuzz = b.addTest(.{
                .name = "fuzz",
                .root_module = suite_mod,
                .filters = &.{"fuzz:"},
                .use_llvm = true, // the self-hosted backend emits no coverage points
            });
            b.step("fuzz", "The coverage-guided fuzz test; add --fuzz=1M").dependOn(&b.addRunArtifact(fuzz).step);
        }
    }

    const exe = b.addExecutable(.{ .name = "zluks", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    exe.root_module.addImport("zig_luks", mod);
    b.installArtifact(exe);

    // Header corpus checker, run by tools/cryptsetup_corpus.sh over cryptsetup's own test images.
    const corpus = b.addExecutable(.{ .name = "luks-corpus", .root_module = b.createModule(.{
        .root_source_file = b.path("src/corpus.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    corpus.root_module.addImport("zig_luks", mod);
    b.step("corpus", "Build the header corpus checker (see tools/cryptsetup_corpus.sh)")
        .dependOn(&b.addInstallArtifact(corpus, .{}).step);

    // Test tool for tools/differential.py. It prints volume keys: never installed by default.
    const answer = b.addExecutable(.{ .name = "luks-answer", .root_module = b.createModule(.{
        .root_source_file = b.path("src/answer.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    answer.root_module.addImport("zig_luks", mod);
    b.step("answer", "Build the answering side of tools/differential.py")
        .dependOn(&b.addInstallArtifact(answer, .{}).step);

    const sequence = b.addExecutable(.{ .name = "luks-sequence-fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("src/sequence_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    sequence.root_module.addImport("zig_luks", mod);
    b.step("sequence-fuzz", "Build the fuzzer of update sequences, disk failures and power cuts")
        .dependOn(&b.addInstallArtifact(sequence, .{}).step);

    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_luks-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = std.builtin.OptimizeMode.ReleaseSmall,
            }),
        });
        freestanding.dependOn(&obj.step);
    }
    test_step.dependOn(freestanding);
    b.getInstallStep().dependOn(freestanding);
}
