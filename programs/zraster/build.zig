const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    // The core: freestanding-safe, no libc, allocators passed in.
    const mod = b.addModule("zraster", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Host-only harness shared with zfont and zui: golden frames (SHA-256 + PNG).
    const png = b.createModule(.{
        .root_source_file = b.path("../zig-qrcode/src/png.zig"),
        .target = target,
        .optimize = optimize,
    });
    const harness = b.addModule("zraster_testing", .{
        .root_source_file = b.path("src/testing/harness.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    harness.addImport("zraster", mod);
    harness.addImport("png", png);

    const test_step = b.step("test", "Unit, property, fuzz-seed and golden tests; freestanding compile check");

    // Unit tests inside the core's own files.
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Property and golden tests, against the module as a consumer sees it.
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    suite_mod.addImport("zraster", mod);
    suite_mod.addImport("zraster_testing", harness);
    suite_mod.addImport("goldens", goldenManifest(b, "goldens/manifest.txt"));
    suite_mod.addOptions("build_options", opts);
    const suite = b.addTest(.{ .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path("."));
    if (update_goldens) run_suite.has_side_effects = true;
    test_step.dependOn(&run_suite.step);

    const fs_step = freestandingCheck(b, "zraster", b.path("src/freestanding.zig"), null);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// `goldens/manifest.txt` embedded at compile time, so a changed golden changes the test binary.
pub fn goldenManifest(b: *std.Build, manifest: []const u8) *std.Build.Module {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path(manifest), "manifest.txt");
    const root = wf.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n");
    return b.createModule(.{ .root_source_file = root });
}

/// Compile the core for x86_64-freestanding and aarch64-freestanding, so an OS call, libc or
/// `std.fs` use in the core fails the build.
pub fn freestandingCheck(
    b: *std.Build,
    name: []const u8,
    root: std.Build.LazyPath,
    imports: ?*const fn (*std.Build, std.Build.ResolvedTarget) []const std.Build.Module.Import,
) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    const arches = [_]std.Target.Cpu.Arch{ .x86_64, .aarch64 };
    for (arches) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{
            .root_source_file = root,
            .target = t,
            .optimize = std.builtin.OptimizeMode.ReleaseSmall,
        });
        if (imports) |f| for (f(b, t)) |imp| m.addImport(imp.name, imp.module);
        const obj = b.addObject(.{ .name = b.fmt("{s}-{s}-freestanding", .{ name, @tagName(arch) }), .root_module = m });
        // Installing the object makes the compiler generate code, not only analyse it.
        const install = b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } });
        step.dependOn(&install.step);
    }
    return step;
}
