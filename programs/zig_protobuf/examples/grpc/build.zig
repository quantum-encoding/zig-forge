const std = @import("std");
const zig_protobuf = @import("zig_protobuf");

/// A package of its own, so that zig_protobuf does not depend on zig_tls.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zig_protobuf", .{ .target = target, .optimize = optimize });
    const tls = b.dependency("zig_tls", .{ .target = target, .optimize = optimize }).module("zig_tls");
    const protos = zig_protobuf.generate(b, dep.namedLazyPath("zprotoc"), dep.module("protobuf"), .{
        .roots = &.{b.path("protos")},
        .files = &.{"interop.proto"},
    });
    for ([_][4][]const u8{
        .{ "grpc-server", "server.zig", "run-server", "Run the server: -- <port> [<chain.pem> <key.pem>]" },
        .{ "grpc-client", "client.zig", "run-client", "Run the client: -- <ip> <port> [--tls <name> <roots.pem>] all | <test>..." },
    }) |x| {
        const exe = b.addExecutable(.{ .name = x[0], .use_llvm = true, .root_module = b.createModule(.{ .root_source_file = b.path(x[1]), .target = target, .optimize = optimize }) });
        exe.root_module.addImport("grpc", dep.module("grpc"));
        exe.root_module.addImport("zig_tls", tls);
        exe.root_module.addImport("protos", protos);
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
        b.step(x[2], x[3]).dependOn(&run.step);
    }
}
