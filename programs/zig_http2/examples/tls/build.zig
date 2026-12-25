const std = @import("std");

/// A package of its own, so that zig_http2 does not depend on zig_tls.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const http2 = b.dependency("zig_http2", .{ .target = target, .optimize = optimize });
    const tls = b.dependency("zig_tls", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{ .name = "h2-server", .root_module = b.createModule(.{
        .root_source_file = b.path("h2_server.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    exe.root_module.addImport("http2", http2.module("http2"));
    exe.root_module.addImport("routes", http2.module("example-routes"));
    exe.root_module.addImport("zig_tls", tls.module("zig_tls"));
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run it: -- <port> <chain.pem> <key.pem>").dependOn(&run.step);
}
