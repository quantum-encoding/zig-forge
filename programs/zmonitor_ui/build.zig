const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const imports = [_]std.Build.Module.Import{
        .{ .name = "zraster", .module = zr.module("zraster") },
        .{ .name = "zui", .module = b.dependency("zui", .{ .target = target, .optimize = optimize }).module("zui") },
        .{ .name = "zcomp_client", .module = b.dependency("zcomp", .{ .target = target, .optimize = optimize }).module("zcomp_client") },
    };
    // Names of programs are shown as those of files are.
    const names = b.createModule(.{ .root_source_file = b.path("../zfiles_ui/src/names.zig"), .target = target, .optimize = optimize });
    const mod = b.addModule("zmonitor_ui", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .imports = &imports });

    mod.addImport("names", names);
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    const goldens = b.createModule(.{ .root_source_file = wf.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n") });
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &imports });
    suite_mod.addImport("zmonitor_ui", mod);
    suite_mod.addImport("zraster_testing", zr.module("zraster_testing"));
    suite_mod.addImport("goldens", goldens);
    suite_mod.addOptions("build_options", opts);
    const run = b.addRunArtifact(b.addTest(.{ .root_module = suite_mod }));
    run.setCwd(b.path("."));
    if (update_goldens) run.has_side_effects = true;
    b.step("test", "Parsers, samples, the window, and golden frames").dependOn(&run.step);
}
