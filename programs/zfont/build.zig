const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    const parts = core(b, target, optimize);
    // The same modules, registered for dependents (zui): `dep.module("zfont")`.
    const mod = b.addModule("zfont", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    mod.addImport("width", parts.width);
    mod.addImport("static_check", parts.static_check);
    const bundled = b.addModule("zfont_bundled", .{ .root_source_file = b.path("bundled.zig"), .target = target, .optimize = optimize });
    bundled.addImport("static_check", parts.static_check);

    const test_step = b.step("test", "Unit, property, fuzz-seed and golden tests; freestanding compile check");

    const unit_mod = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    unit_mod.addImport("width", parts.width);
    unit_mod.addImport("static_check", parts.static_check);
    unit_mod.addImport("bundled", parts.bundled);
    const unit = b.addTest(.{ .root_module = unit_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    suite_mod.addImport("zfont", mod);
    suite_mod.addImport("bundled", bundled);
    suite_mod.addImport("static_check", parts.static_check);
    suite_mod.addImport("zraster", zr.module("zraster"));
    suite_mod.addImport("zraster_testing", zr.module("zraster_testing"));
    suite_mod.addImport("goldens", goldenManifest(b, "goldens/manifest.txt"));
    suite_mod.addOptions("build_options", opts);
    const suite = b.addTest(.{ .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path("."));
    if (update_goldens) run_suite.has_side_effects = true;
    test_step.dependOn(&run_suite.step);

    const dump_mod = b.createModule(.{ .root_source_file = b.path("tools/dump.zig"), .target = target, .optimize = optimize });
    dump_mod.addImport("zfont", mod);
    const dump = b.addExecutable(.{ .name = "dump", .root_module = dump_mod });
    b.step("dump", "Build tools/dump.zig, for tools/judge.py").dependOn(&b.addInstallArtifact(dump, .{}).step);

    const fs_step = freestandingCheck(b, "zfont", b.path("src/freestanding.zig"), fsImports);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

const Parts = struct {
    zfont: *std.Build.Module,
    bundled: *std.Build.Module,
    static_check: *std.Build.Module,
    width: *std.Build.Module,
};

/// The core module and what it imports, for `target`.
fn core(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Parts {
    // zig_tui's Unicode 17 width table, imported (not copied): GUI_SPEC §3.5, §4.3.
    const width = b.createModule(.{ .root_source_file = b.path("../zig_tui/src/core/width.zig"), .target = target, .optimize = optimize });
    const static_check = b.createModule(.{ .root_source_file = b.path("src/static_check.zig"), .target = target, .optimize = optimize });
    const bundled = b.createModule(.{ .root_source_file = b.path("bundled.zig"), .target = target, .optimize = optimize });
    bundled.addImport("static_check", static_check);
    const zfont = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    zfont.addImport("width", width);
    zfont.addImport("static_check", static_check);
    return .{ .zfont = zfont, .bundled = bundled, .static_check = static_check, .width = width };
}

fn fsImports(b: *std.Build, t: std.Build.ResolvedTarget) []const std.Build.Module.Import {
    const p = core(b, t, std.builtin.OptimizeMode.ReleaseSmall);
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "zfont", .module = p.zfont },
        .{ .name = "bundled", .module = p.bundled },
    }) catch @panic("OOM");
}

/// `goldens/manifest.txt` embedded at compile time, so a changed golden changes the test binary.
fn goldenManifest(b: *std.Build, manifest: []const u8) *std.Build.Module {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path(manifest), "manifest.txt");
    const root = wf.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n");
    return b.createModule(.{ .root_source_file = root });
}

/// Compile the core for x86_64-freestanding and aarch64-freestanding, generating code, so an
/// OS call, libc or `std.fs` use in the core fails the build.
fn freestandingCheck(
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
        const install = b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } });
        step.dependOn(&install.step);
    }
    return step;
}
