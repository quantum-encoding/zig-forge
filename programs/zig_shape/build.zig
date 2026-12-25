const std = @import("std");

const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: freestanding-safe, no libc, no I/O, allocators passed in.
    const mod = b.addModule("zig_shape", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ from the current renderer") orelse false;
    // Shaped text on a zraster canvas through zfont's glyph cache.
    const zfont = b.dependency("zfont", .{ .target = target, .optimize = optimize });
    const zraster = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const draw = b.addModule("zig_shape_draw", .{
        .root_source_file = b.path("src/draw.zig"),
        .target = target,
        .optimize = optimize,
    });
    draw.addImport("zig_shape", mod);
    draw.addImport("zfont", zfont.module("zfont"));
    draw.addImport("zraster", zraster.module("zraster"));

    const test_step = b.step("test", "Unit, conformance and fuzz-seed tests; freestanding compile check");

    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // The Unicode conformance files run 880,000 cases: always built with the safety checks on
    // and the optimiser too, so `zig build test` stays quick in every mode.
    const safe = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    const unicode_mod = b.createModule(.{
        .root_source_file = b.path("src/unicode_tests.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    unicode_mod.addImport("zig_shape", safe);
    unicode_mod.addImport("unicode_vectors", b.createModule(.{ .root_source_file = b.path("testdata/unicode/vectors.zig") }));
    const unicode = b.addTest(.{ .name = "unicode", .root_module = unicode_mod });
    const run_unicode = b.addRunArtifact(unicode);
    test_step.dependOn(&run_unicode.step);
    b.step("test-unicode", "Only the Unicode conformance files").dependOn(&run_unicode.step);

    const conformance = b.createModule(.{
        .root_source_file = b.path("src/conformance.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    conformance.addImport("zig_shape", safe);
    const shape_vectors = b.createModule(.{ .root_source_file = b.path("testdata/shape/vectors.zig") });
    const shape_mod = b.createModule(.{
        .root_source_file = b.path("src/shape_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    shape_mod.addImport("zig_shape", mod);
    shape_mod.addImport("shape_vectors", shape_vectors);
    const shaping = b.addTest(.{ .name = "shaping", .root_module = shape_mod });
    const run_shaping = b.addRunArtifact(shaping);
    test_step.dependOn(&run_shaping.step);
    b.step("test-shape", "Only the shaping vectors and fuzz seeds").dependOn(&run_shaping.step);

    const limit_mod = b.createModule(.{
        .root_source_file = b.path("src/limit_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    limit_mod.addImport("zig_shape", mod);
    const run_limits = b.addRunArtifact(b.addTest(.{ .name = "limits", .root_module = limit_mod }));
    test_step.dependOn(&run_limits.step);
    b.step("test-limits", "Only the work and arithmetic limits").dependOn(&run_limits.step);

    const golden_files = b.addWriteFiles();
    _ = golden_files.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    const goldens = b.createModule(.{ .root_source_file = golden_files.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n") });
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const draw_mod = b.createModule(.{
        .root_source_file = b.path("src/draw_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    draw_mod.addImport("zig_shape", mod);
    draw_mod.addImport("zig_shape_draw", draw);
    draw_mod.addImport("zfont", zfont.module("zfont"));
    draw_mod.addImport("zfont_bundled", zfont.module("zfont_bundled"));
    draw_mod.addImport("zraster", zraster.module("zraster"));
    draw_mod.addImport("zraster_testing", zraster.module("zraster_testing"));
    draw_mod.addImport("shape_vectors", shape_vectors);
    draw_mod.addImport("goldens", goldens);
    draw_mod.addOptions("build_options", opts);
    const drawing = b.addTest(.{ .name = "drawing", .root_module = draw_mod, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    const run_drawing = b.addRunArtifact(drawing);
    run_drawing.setCwd(b.path("."));
    if (update_goldens) run_drawing.has_side_effects = true;
    test_step.dependOn(&run_drawing.step);
    b.step("test-draw", "Only the rendered sample").dependOn(&run_drawing.step);

    const runner_mod = b.createModule(.{
        .root_source_file = b.path("tools/hb_conformance.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    runner_mod.addImport("conformance", conformance);
    const runner = b.addExecutable(.{ .name = "hb-conformance", .root_module = runner_mod });
    const run_runner = b.addRunArtifact(runner);
    run_runner.addPassthruArgs();
    b.step("hb-conformance", "Run HarfBuzz's shaping tests: -- <vectors.txt> <font directory> [-v] [filter]").dependOn(&run_runner.step);
    b.step("tools", "Install the conformance runner").dependOn(&b.addInstallArtifact(runner, .{}).step);

    const hostile = b.createModule(.{
        .root_source_file = b.path("src/hostile.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    hostile.addImport("zig_shape", safe);
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tools/fuzz_fonts.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    });
    fuzz_mod.addImport("hostile", hostile);
    const run_fuzz = b.addRunArtifact(b.addExecutable(.{ .name = "fuzz-fonts", .root_module = fuzz_mod }));
    run_fuzz.addPassthruArgs();
    b.step("fuzz-fonts", "Shape with damaged fonts: -- <seconds> <seed> <font.ttf>...").dependOn(&run_fuzz.step);

    const fs_step = freestandingCheck(b);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// Compile the core for x86_64-freestanding and aarch64-freestanding, generating code.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_shape", core);
        const obj = b.addObject(.{ .name = b.fmt("zig_shape-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
