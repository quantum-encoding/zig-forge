const std = @import("std");

/// A package of its own, so that zig_http2 does not depend on zig_tls.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const http2 = b.dependency("zig_http2", .{ .target = target, .optimize = optimize });
    const tls = b.dependency("zig_tls", .{ .target = target, .optimize = optimize });

    for ([_][4][]const u8{
        .{ "h2-server", "h2_server.zig", "run", "Run the server: -- <port> <chain.pem> <key.pem>" },
        .{ "h2-client", "h2_client.zig", "run-client", "Run the client: -- <ip> <port> <name> <roots.pem> <path>..." },
    }) |x| {
        const exe = b.addExecutable(.{ .name = x[0], .root_module = b.createModule(.{
            .root_source_file = b.path(x[1]),
            .target = target,
            .optimize = optimize,
        }) });
        exe.root_module.addImport("http2", http2.module("http2"));
        exe.root_module.addImport("routes", http2.module("example-routes"));
        exe.root_module.addImport("requests", http2.module("example-requests"));
        exe.root_module.addImport("zig_tls", tls.module("zig_tls"));
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
        b.step(x[2], x[3]).dependOn(&run.step);
    }
}
