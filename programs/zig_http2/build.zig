const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The Huffman code of RFC 7541 Appendix B: one file, no imports. QPACK (RFC 9204) uses the
    // same code, so it is a module of its own.
    const huffman = b.addModule("huffman", .{
        .root_source_file = b.path("src/huffman.zig"),
        .target = target,
        .optimize = optimize,
    });

    // HPACK and the HTTP/2 connection: freestanding-safe, no OS calls, no libc; the caller
    // passes the allocator, the bytes and the clock.
    const http2 = b.addModule("http2", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    http2.addImport("huffman", huffman);

    const test_step = b.step("test", "Vectors, protocol, property and fuzz-corpus tests; freestanding compile check");
    // Two binaries, so that the long property tests run beside the rest.
    for ([_][2][]const u8{ .{ "test-unit", "src/tests.zig" }, .{ "test-property", "src/property_test.zig" } }) |x| {
        const m = b.createModule(.{ .root_source_file = b.path(x[1]), .target = target, .optimize = optimize });
        m.addImport("http2", http2);
        m.addImport("huffman", huffman);
        const run = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        b.step(x[0], b.fmt("Only {s}", .{x[1]})).dependOn(&run.step);
        test_step.dependOn(&run.step);
    }

    const suite = b.addExecutable(.{ .name = "hpack-suite", .root_module = b.createModule(.{
        .root_source_file = b.path("src/hpack_suite.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    suite.root_module.addImport("http2", http2);
    const run_suite = b.addRunArtifact(suite);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_suite.addPassthruArgs() else if (b.args) |a| run_suite.addArgs(a);
    b.step("hpack-suite", "Run a checkout of http2jp/hpack-test-case: -- <dir>").dependOn(&run_suite.step);

    // Shared with the package in examples/tls.
    const routes = b.addModule("example-routes", .{
        .root_source_file = b.path("examples/routes.zig"),
        .target = target,
        .optimize = optimize,
    });
    routes.addImport("http2", http2);
    const requests = b.addModule("example-requests", .{
        .root_source_file = b.path("examples/requests.zig"),
        .target = target,
        .optimize = optimize,
    });
    requests.addImport("http2", http2);

    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "soak", "src/soak.zig", "soak" },
        .{ "trace", "src/trace.zig", "trace" },
        .{ "h2c-server", "examples/h2c_server.zig", "example-server" },
        .{ "h2c-client", "examples/h2c_client.zig", "example-client" },
    }) |x| {
        const exe = b.addExecutable(.{ .name = x[0], .root_module = b.createModule(.{
            .root_source_file = b.path(x[1]),
            .target = target,
            .optimize = optimize,
        }) });
        exe.root_module.addImport("http2", http2);
        exe.root_module.addImport("routes", routes);
        exe.root_module.addImport("requests", requests);
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
        b.step(x[2], b.fmt("Run {s}", .{x[1]})).dependOn(&run.step);
    }

    const fs_step = freestandingCheck(b);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// Compile the core for freestanding targets, so an OS call or libc use in it fails the build.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const huffman = b.createModule(.{ .root_source_file = b.path("src/huffman.zig"), .target = t, .optimize = std.builtin.OptimizeMode.ReleaseSmall });
        const core = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = std.builtin.OptimizeMode.ReleaseSmall });
        core.addImport("huffman", huffman);
        const obj = b.addObject(.{ .name = b.fmt("http2-{s}-freestanding", .{@tagName(arch)}), .root_module = core });
        step.dependOn(&obj.step);
    }
    return step;
}
