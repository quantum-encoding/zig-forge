const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    const deps = Deps.get(b, target, optimize);
    const mod = b.addModule("zui", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    deps.wire(mod);

    const test_step = b.step("test", "Unit, property and golden tests; freestanding compile check");

    const unit_mod = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    deps.wire(unit_mod);
    const unit = b.addTest(.{ .root_module = unit_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    suite_mod.addImport("zui", mod);
    suite_mod.addImport("zraster", deps.zraster);
    // Host-only: absent when a dependent asks for the module for a freestanding target.
    if (deps.zraster_testing) |t| suite_mod.addImport("zraster_testing", t);
    suite_mod.addImport("goldens", goldenManifest(b, "goldens/manifest.txt"));
    suite_mod.addOptions("build_options", opts);
    const suite = b.addTest(.{ .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path("."));
    if (update_goldens) run_suite.has_side_effects = true;
    test_step.dependOn(&run_suite.step);

    const fs_step = freestandingCheck(b, "zui", b.path("src/freestanding.zig"), fsImports);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// zraster, zfont (with its bundled fonts) and zig_toml, for one target.
const Deps = struct {
    zraster: *std.Build.Module,
    zraster_testing: ?*std.Build.Module,
    zfont: *std.Build.Module,
    bundled: *std.Build.Module,
    toml: *std.Build.Module,

    fn get(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Deps {
        const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
        const zf = b.dependency("zfont", .{ .target = target, .optimize = optimize });
        const freestanding = target.result.os.tag == .freestanding;
        return .{
            .zraster = zr.module("zraster"),
            .zraster_testing = if (freestanding) null else zr.module("zraster_testing"),
            .zfont = zf.module("zfont"),
            .bundled = zf.module("zfont_bundled"),
            .toml = b.createModule(.{ .root_source_file = b.path("../zig_toml/src/lib.zig"), .target = target, .optimize = optimize }),
        };
    }

    fn wire(d: Deps, m: *std.Build.Module) void {
        m.addImport("zraster", d.zraster);
        m.addImport("zfont", d.zfont);
        m.addImport("zfont_bundled", d.bundled);
        m.addImport("toml", d.toml);
    }
};

fn fsImports(b: *std.Build, t: std.Build.ResolvedTarget) []const std.Build.Module.Import {
    const d = Deps.get(b, t, std.builtin.OptimizeMode.ReleaseSmall);
    const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = std.builtin.OptimizeMode.ReleaseSmall });
    d.wire(m);
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "zui", .module = m },
        .{ .name = "zraster", .module = d.zraster },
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
