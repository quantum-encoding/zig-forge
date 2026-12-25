const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The protocol core: no sockets, no clock, no libc. The caller passes datagrams, times,
    // randomness and an allocator in (README.md, "Using it").
    const mod = b.addModule("zig_quic", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zig_tls", b.dependency("zig_tls", .{ .target = target, .optimize = optimize }).module("zig_tls"));

    const test_step = b.step("test", "Unit, vector, hostile-input and fuzz-seed tests; freestanding compile check");
    const filter = b.option([]const u8, "test-filter", "Run only the tests whose name contains this");
    // Whole handshakes take most of a second of curve arithmetic without optimisation, and the
    // virtual-network tests do thousands. ReleaseSafe keeps every safety check.
    const Optimize = std.builtin.OptimizeMode;
    const heavy: Optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    for ([_]struct { []const u8, Optimize }{ .{ "codec", optimize }, .{ "network", heavy } }) |t| {
        const name, const mode = t;
        const lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = mode });
        lib.addImport("zig_tls", b.dependency("zig_tls", .{ .target = target, .optimize = mode }).module("zig_tls"));
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}_tests.zig", .{name})),
            .target = target,
            .optimize = mode,
        });
        suite_mod.addImport("zig_quic", lib);
        suite_mod.addAnonymousImport("rfc9001_appendix_a", .{ .root_source_file = b.path("testdata/rfc9001_appendix_a.txt") });
        const suite = b.addTest(.{
            .name = name,
            .root_module = suite_mod,
            .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{},
        });
        test_step.dependOn(&b.addRunArtifact(suite).step);
    }

    // Peers for interop/run.py.
    const interop = b.step("interop-peers", "Build the programs interop/run.py runs");
    const certs = b.createModule(.{ .root_source_file = b.path("src/test_certs.zig") });
    for ([_][]const u8{"echo"}) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("interop/{s}.zig", .{name})), .target = target, .optimize = optimize });
        m.addImport("zig_quic", mod);
        m.addImport("test_certs", certs);
        const exe = b.addExecutable(.{ .name = b.fmt("interop-{s}", .{name}), .root_module = m });
        interop.dependOn(&b.addInstallArtifact(exe, .{}).step);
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
        const small = std.builtin.OptimizeMode.ReleaseSmall;
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = small });
        m.addImport("zig_tls", b.dependency("zig_tls", .{ .target = t, .optimize = small }).module("zig_tls"));
        const obj = b.addObject(.{ .name = b.fmt("zig_quic-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
