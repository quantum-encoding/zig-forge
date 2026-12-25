const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Sans-I/O and libc-free on Linux; `system.zig` is only compiled by programs that use it.
    const mod = b.addModule("zig_tls", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Debug big-number arithmetic is some fifty times slower. ReleaseSafe keeps every safety
    // check, so it is what the tests are built with; Debug compiles sooner, for tools/mutate.py.
    const Optimize = std.builtin.OptimizeMode;
    const test_optimize = b.option(Optimize, "test-optimize", "How to build the tests (default ReleaseSafe)") orelse
        if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = test_optimize,
    });

    const test_step = b.step("test", "RFC 8448 traces, negative, property, std client and freestanding checks");

    const unit = b.addTest(.{ .name = "unit", .root_module = test_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Against the module as a consumer sees it. Three programs, so they build side by side.
    for ([_][]const u8{ "tests", "std_client_test", "fuzz_test" }) |name| {
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = test_optimize,
        });
        suite_mod.addImport("zig_tls", test_mod);
        suite_mod.addAnonymousImport("rfc8448.txt", .{ .root_source_file = b.path("testdata/rfc8448.txt") });
        const suite = b.addTest(.{ .name = name, .root_module = suite_mod });
        test_step.dependOn(&b.addRunArtifact(suite).step);
    }

    // The core must not need an operating system.
    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_tls-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = std.builtin.OptimizeMode.ReleaseSmall,
            }),
        });
        freestanding.dependOn(&obj.step);
    }
    test_step.dependOn(freestanding);

    // A small server for the interop runner (tools/interop.py) and for trying things by hand.
    const server_mod = b.createModule(.{
        .root_source_file = b.path("tools/server.zig"),
        .target = target,
        .optimize = optimize,
    });
    server_mod.addImport("zig_tls", mod);
    const server = b.addExecutable(.{ .name = "zig-tls-server", .root_module = server_mod });
    b.installArtifact(server);

    // Its counterpart, for tools/interop_client.py.
    const client_mod = b.createModule(.{
        .root_source_file = b.path("tools/client.zig"),
        .target = target,
        .optimize = optimize,
    });
    client_mod.addImport("zig_tls", mod);
    b.installArtifact(b.addExecutable(.{ .name = "zig-tls-client", .root_module = client_mod }));

    // Certificate chains with known verdicts (tools/limbo.sh).
    const limbo_mod = b.createModule(.{
        .root_source_file = b.path("tools/limbo.zig"),
        .target = target,
        .optimize = optimize,
    });
    limbo_mod.addImport("zig_tls", mod);
    const limbo = b.addExecutable(.{ .name = "zig-tls-limbo", .root_module = limbo_mod });
    b.step("limbo", "Build the runner for x509-limbo").dependOn(&b.addInstallArtifact(limbo, .{}).step);

    // Client and server on a simulated network, for as long as one likes.
    const soak_mod = b.createModule(.{
        .root_source_file = b.path("tools/soak.zig"),
        .target = target,
        .optimize = optimize,
    });
    soak_mod.addImport("zig_tls", mod);
    soak_mod.addAnonymousImport("test_keys", .{ .root_source_file = b.path("src/test_keys.zig") });
    soak_mod.addAnonymousImport("test_chains", .{ .root_source_file = b.path("src/test_chains.zig") });
    const soak = b.addExecutable(.{ .name = "zig-tls-soak", .root_module = soak_mod });
    b.step("soak", "Build the soak test").dependOn(&b.addInstallArtifact(soak, .{}).step);

    // The shim BoringSSL's test runner drives (tools/bogo.sh).
    const shim_mod = b.createModule(.{
        .root_source_file = b.path("tools/bogo_shim.zig"),
        .target = target,
        .optimize = optimize,
    });
    shim_mod.addImport("zig_tls", mod);
    const shim = b.addExecutable(.{ .name = "zig-tls-bogo-shim", .root_module = shim_mod });
    b.step("bogo-shim", "Build the shim for BoringSSL's BoGo runner").dependOn(&b.addInstallArtifact(shim, .{}).step);
}
