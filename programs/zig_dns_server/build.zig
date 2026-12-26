//!   zig build          dns-server
//!   zig build test     the tests
//!   zig build tools    what other servers are compared with, and the fuzzer (tools/)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // =========================================================================
    // DNS SERVER LIBRARY MODULE
    // =========================================================================
    const dns_module = b.addModule("dns", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // DNS over TLS runs on the in-tree TLS 1.3 server.
    const tls_module = b.createModule(.{
        .root_source_file = b.path("../zig_tls/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    dns_module.addImport("zig_tls", tls_module);
    dns_module.addAnonymousImport("zig_tls_test_keys", .{ .root_source_file = b.path("../zig_tls/src/test_keys.zig") }); // tests only

    // =========================================================================
    // DNS SERVER EXECUTABLE
    // =========================================================================
    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_module.addImport("dns", dns_module);

    const dns_exe = b.addExecutable(.{
        .name = "dns-server",
        .root_module = cli_module,
    });
    b.installArtifact(dns_exe);

    // Run command
    const run_cmd = b.addRunArtifact(dns_exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the DNS server");
    run_step.dependOn(&run_cmd.step);

    // =========================================================================
    // TESTS
    // =========================================================================
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    test_module.addImport("zig_tls", tls_module);
    test_module.addAnonymousImport("zig_tls_test_keys", .{ .root_source_file = b.path("../zig_tls/src/test_keys.zig") });

    const lib_tests = b.addTest(.{
        .root_module = test_module,
    });

    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_tests.step);

    const tools = b.step("tools", "Build the tools of the audit");
    for ([_][]const u8{ "dump", "fuzz" }) |name| {
        const exe = b.addExecutable(.{ .name = b.fmt("dns-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        exe.root_module.addImport("dns", dns_module);
        tools.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}
