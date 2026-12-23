const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zraster = b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster");

    const mod = b.addModule("zwin", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("zraster", zraster);
    if (target.result.os.tag == .macos) {
        for ([_][]const u8{ "AppKit", "QuartzCore", "CoreGraphics", "CoreFoundation", "IOSurface", "Metal", "GameController" }) |f| mod.linkFramework(f, .{});
        mod.linkSystemLibrary("objc", .{});
    }

    const example = b.addExecutable(.{ .name = "zwin-paint", .root_module = b.createModule(.{
        .root_source_file = b.path("example/paint.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    example.root_module.addImport("zwin", mod);
    example.root_module.addImport("zraster", zraster);
    b.installArtifact(example);
    const run = b.addRunArtifact(example);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Open the paint example").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Unit tests, headless runs, Objective-C and Metal round trips").dependOn(&b.addRunArtifact(tests).step);
}
