const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;

    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const zui = b.dependency("zui", .{ .target = target, .optimize = optimize }).module("zui");
    const client = b.dependency("zcomp", .{ .target = target, .optimize = optimize }).module("zcomp_client");
    const imports = [_]std.Build.Module.Import{
        .{ .name = "engine", .module = engine(b, b.path("../zterm_plex/src"), target, optimize) },
        .{ .name = "zraster", .module = zr.module("zraster") },
        .{ .name = "zui", .module = zui },
        .{ .name = "zcomp_client", .module = client },
        .{ .name = "names", .module = b.createModule(.{ .root_source_file = b.path("../zfiles_ui/src/names.zig"), .target = target, .optimize = optimize }) },
    };
    // The emulator reads the clock through libc; on a system without one the program gives it
    // `clock_gettime` itself.
    const mod = b.addModule("zterm_ui", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .imports = &imports });

    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    _ = wf.addCopyFile(b.path("goldens/screen.vt"), "screen.vt");
    const goldens = b.createModule(.{ .root_source_file = wf.add("goldens.zig",
        \\pub const manifest = @embedFile("manifest.txt");
        \\pub const screen = @embedFile("screen.vt");
        \\
    ) });
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    const suite_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &imports });
    suite_mod.addImport("zterm_ui", mod);
    suite_mod.addImport("zraster_testing", zr.module("zraster_testing"));
    suite_mod.addImport("goldens", goldens);
    suite_mod.addImport("tui_input", b.createModule(.{ .root_source_file = b.path("../zig_tui/src/input/parser.zig"), .target = target, .optimize = optimize }));
    suite_mod.addOptions("build_options", opts);
    const run = b.addRunArtifact(b.addTest(.{ .root_module = suite_mod }));
    run.setCwd(b.path("."));
    if (update_goldens) run.has_side_effects = true;
    b.step("test", "Key and mouse encodings, the widget's behaviour, and golden frames").dependOn(&run.step);
}

/// zterm_plex's emulator without the rest of it: the files that make no system calls but for the
/// clock, copied beside a root that names them.
fn engine(b: *std.Build, from: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const wf = b.addWriteFiles();
    for ([_][]const u8{ "terminal.zig", "parser.zig", "config.zig", "graphics.zig", "sys.zig", "win32.zig" }) |f| {
        _ = wf.addCopyFile(from.path(b, f), f);
    }
    const root = wf.add("engine.zig",
        \\pub const terminal = @import("terminal.zig");
        \\pub const parser = @import("parser.zig");
        \\pub const config = @import("config.zig");
        \\
    );
    return b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize, .link_libc = target.result.os.tag.isDarwin() });
}
