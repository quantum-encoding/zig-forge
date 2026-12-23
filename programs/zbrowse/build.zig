const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zf = b.dependency("zfont", .{ .target = target, .optimize = optimize });
    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const fonts = b.createModule(.{ .root_source_file = b.path("fonts/fonts.zig"), .target = target, .optimize = optimize });

    // The page engine: no network, no files, no libc.
    const core = b.addModule("zbrowse_core", .{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize });
    core.addImport("zfont", zf.module("zfont"));
    core.addImport("zfont_bundled", zf.module("zfont_bundled"));
    core.addImport("zraster", zr.module("zraster"));
    core.addImport("fonts", fonts);

    const zw = b.dependency("zwin", .{ .target = target, .optimize = optimize });
    const http = b.dependency("http_sentinel", .{ .target = target, .optimize = optimize });
    const exe_mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    exe_mod.addImport("zbrowse_core", core);
    exe_mod.addImport("zraster", zr.module("zraster"));
    exe_mod.addImport("zwin", zw.module("zwin"));
    exe_mod.addImport("http-sentinel", http.module("http-sentinel"));
    const exe = b.addExecutable(.{ .name = "zbrowse", .root_module = exe_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open the browser").dependOn(&run.step);

    const filter = b.option([]const u8, "filter", "Run only the tests whose name contains this");
    const test_step = b.step("test", "Conformance, unit, hostile-input and golden tests");
    const unit = b.addTest(.{ .root_module = core, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    const run_unit = b.addRunArtifact(unit);
    run_unit.setCwd(b.path("."));
    test_step.dependOn(&run_unit.step);
}
