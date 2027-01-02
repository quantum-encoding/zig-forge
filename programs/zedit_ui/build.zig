const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const imports = [_]std.Build.Module.Import{
        .{ .name = "zraster", .module = zr.module("zraster") },
        .{ .name = "zfont", .module = b.dependency("zfont", .{ .target = target, .optimize = optimize }).module("zfont") },
        .{ .name = "zui", .module = b.dependency("zui", .{ .target = target, .optimize = optimize }).module("zui") },
        .{ .name = "zcomp_client", .module = b.dependency("zcomp", .{ .target = target, .optimize = optimize }).module("zcomp_client") },
        .{ .name = "zedit", .module = b.dependency("zedit", .{ .target = target, .optimize = optimize }).module("zedit") },
        // The lines of a settings file, as the desktop's own.
        .{ .name = "prefs", .module = b.createModule(.{ .root_source_file = b.path("../zsettings_ui/src/prefs.zig"), .target = target, .optimize = optimize }) },
        .{ .name = "zfiles_ui", .module = b.dependency("zfiles_ui", .{ .target = target, .optimize = optimize }).module("zfiles_ui") },
    };
    const mod = b.addModule("zedit_ui", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .imports = &imports });

    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    const goldens = b.createModule(.{ .root_source_file = wf.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n") });
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &imports });
    suite_mod.addImport("zedit_ui", mod);
    suite_mod.addImport("zraster_testing", zr.module("zraster_testing"));
    suite_mod.addImport("goldens", goldens);
    suite_mod.addOptions("build_options", opts);
    const filters = b.option([]const []const u8, "test-filter", "Only tests with this in their name") orelse &.{};
    const run = b.addRunArtifact(b.addTest(.{ .root_module = suite_mod, .filters = filters }));
    run.setCwd(b.path("."));
    if (update_goldens) run.has_side_effects = true;
    b.step("test", "Rows, editing, files with every step failing, the window, and golden frames").dependOn(&run.step);

    const speed_mod = b.createModule(.{ .root_source_file = b.path("src/testing/speed.zig"), .target = target, .optimize = .fast, .link_libc = true, .imports = &imports });
    speed_mod.addImport("zedit_ui", mod);
    const speed = b.addRunArtifact(b.addExecutable(.{ .name = "speed", .root_module = speed_mod }));
    speed.has_side_effects = true;
    b.step("speed", "Time a key in texts of several sizes (with -Doptimize=safe)").dependOn(&speed.step);
}
