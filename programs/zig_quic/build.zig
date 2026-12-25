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
    addDependencies(b, mod, target, optimize);

    const test_step = b.step("test", "Unit, vector, hostile-input and fuzz-seed tests; freestanding compile check");
    const filter = b.option([]const u8, "test-filter", "Run only the tests whose name contains this");
    // Whole handshakes take most of a second of curve arithmetic without optimisation, and the
    // virtual-network tests do thousands. ReleaseSafe keeps every safety check.
    const Optimize = std.builtin.OptimizeMode;
    const heavy: Optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    for ([_]struct { []const u8, Optimize }{ .{ "codec", optimize }, .{ "network", heavy } }) |t| {
        const name, const mode = t;
        const lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = mode });
        addDependencies(b, lib, target, mode);
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}_tests.zig", .{name})),
            .target = target,
            .optimize = mode,
        });
        suite_mod.addImport("zig_quic", lib);
        for ([_][]const u8{ "rfc9001_appendix_a", "rfc9204_appendix_b" }) |file| {
            suite_mod.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}.txt", .{file})) });
        }
        suite_mod.addAnonymousImport("qifs/netbsd-hq.qif", .{ .root_source_file = b.path("testdata/qifs/netbsd-hq.qif") });
        for ([_][]const u8{ "f5", "ls-qpack", "nghttp3", "proxygen", "qthingey", "quinn" }) |who| {
            for ([_][]const u8{ "256.0.1", "256.100.0", "512.100.1", "4096.100.1" }) |variant| {
                const file = b.fmt("qifs/{s}.{s}", .{ who, variant });
                suite_mod.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
            }
        }
        const suite = b.addTest(.{
            .name = name,
            .root_module = suite_mod,
            .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{},
        });
        const run = b.addRunArtifact(suite);
        test_step.dependOn(&run.step);
        // One group alone: `zig build test-codec` compiles in a second.
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Only the {s} tests", .{name})).dependOn(&run.step);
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

/// In-tree only: zig_tls for the server's handshake and the key schedule, zig_http2 for the
/// Huffman code.
fn addDependencies(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    m.addImport("zig_tls", b.dependency("zig_tls", .{ .target = target, .optimize = optimize }).module("zig_tls"));
    m.addImport("huffman", b.dependency("zig_http2", .{ .target = target, .optimize = optimize }).module("huffman"));
}

/// Compile the core for freestanding targets, so an OS call or libc use in it fails the build.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const small = std.builtin.OptimizeMode.ReleaseSmall;
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = small });
        addDependencies(b, m, t, small);
        const obj = b.addObject(.{ .name = b.fmt("zig_quic-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
