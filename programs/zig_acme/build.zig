const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Debug big-number arithmetic is some fifty times slower; ReleaseSafe keeps every check.
    const test_optimize = b.option(Optimize, "test-optimize", "How to build the tests (default ReleaseSafe)") orelse
        if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;

    // The protocol, without I/O.
    _ = core(b, target, optimize, b.addModule("zig_acme", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize }));

    const test_core = core(b, target, test_optimize, b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = test_optimize }));
    const test_step = b.step("test", "Vectors, a scripted server, damaged input and the freestanding check");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "unit", .root_module = test_core })).step);
    for ([_][]const u8{ "anchor_test", "client_test" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = test_optimize });
        m.addImport("zig_acme", test_core);
        for ([_][]const u8{
            "self-signed.txt",      "rfc9500-p256.sec1.txt", "rfc9773-example.txt",    "openssl-pkcs8.txt",      "openssl-csr.der",
            "openssl-tls-alpn.der", "chain.txt",             "chain-wrong-issuer.txt", "chain-leaf-openssl.txt",
        }) |file| m.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = name, .root_module = m })).step);
    }

    // The parts with I/O, and the programs.
    const parts = system(b, target, optimize);
    for ([_][]const u8{ "zacme", "zacme-serve" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})), .target = target, .optimize = optimize, .link_libc = true });
        parts.addTo(m);
        m.addImport("zig_acme_os", parts.os);
        b.installArtifact(b.addExecutable(.{ .name = name, .root_module = m }));
    }
    const test_parts = system(b, target, test_optimize);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "os", .root_module = test_parts.os })).step);

    // The core must not need an operating system. Installed, so that code is generated too.
    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_acme", core(b, t, Optimize.ReleaseSmall, b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall })));
        const obj = b.addObject(.{ .name = b.fmt("zig_acme-{s}", .{@tagName(arch)}), .root_module = m });
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/zig_acme-{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(freestanding);
}

fn core(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize, m: *std.Build.Module) *std.Build.Module {
    m.addImport("zig_tls", b.createModule(.{ .root_source_file = b.path("../zig_tls/src/root.zig"), .target = target, .optimize = optimize }));
    return m;
}

const Parts = struct {
    acme: *std.Build.Module,
    zerve: *std.Build.Module,
    sentinel: *std.Build.Module,
    os: *std.Build.Module,

    fn addTo(p: Parts, m: *std.Build.Module) void {
        m.addImport("zig_acme", p.acme);
        m.addImport("zerve", p.zerve);
        m.addImport("http-sentinel", p.sentinel);
    }
};

/// One zig_tls among them all, or their types would differ.
fn system(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) Parts {
    const o: std.Build.Module.CreateOptions = .{ .target = target, .optimize = optimize };
    const make = struct {
        fn f(owner: *std.Build, options: std.Build.Module.CreateOptions, path: []const u8, libc: bool) *std.Build.Module {
            var with = options;
            with.root_source_file = owner.path(path);
            with.link_libc = if (libc) true else null;
            return owner.createModule(with);
        }
    }.f;
    const tls = make(b, o, "../zig_tls/src/root.zig", false);
    const acme = make(b, o, "src/root.zig", false);
    acme.addImport("zig_tls", tls);
    const zerve = make(b, o, "../zerve/src/lib.zig", true);
    zerve.addImport("zig_tls", tls);
    const sentinel = make(b, o, "../http_sentinel/src/lib.zig", false);
    sentinel.addAnonymousImport("zig_inflate", .{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });
    const os = b.createModule(.{ .root_source_file = b.path("src/os/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const parts: Parts = .{ .acme = acme, .zerve = zerve, .sentinel = sentinel, .os = os };
    parts.addTo(os);
    return parts;
}
