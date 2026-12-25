const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("zig_age", options(b, "src/root.zig", target, optimize));
    imports(b, core, target, optimize);

    const version = b.addOptions();
    version.addOption([]const u8, "text", @import("build.zig.zon").version);
    const streams = b.addSystemCommand(&.{"/bin/sh"});
    streams.addFileArg(b.path("tools/streams.sh"));
    for ([_][2][]const u8{ .{ "zage", "src/cli/zage.zig" }, .{ "zage-keygen", "src/cli/keygen.zig" } }) |tool| {
        const m = b.createModule(options(b, tool[1], target, optimize));
        m.addImport("zig_age", core);
        m.addOptions("version", version);
        m.strip = optimize != Optimize.Debug;
        const exe = b.addExecutable(.{ .name = tool[0], .root_module = m, .use_llvm = true });
        b.installArtifact(exe);
        streams.addArtifactArg(exe);
    }
    _ = streams.addOutputDirectoryArg("streams");
    streams.expectExitCode(0);

    const test_step = b.step("test", "Vectors, hostile input, the tools, freestanding check");
    // Checks stay on; the vectors with 16 MiB of content need the speed.
    const checked = Optimize.ReleaseSafe;
    const suite = b.createModule(options(b, "src/tests.zig", target, checked));
    imports(b, suite, target, checked);
    suite.addAnonymousImport("vectors", .{ .root_source_file = b.path("testdata/vectors.zig") });
    suite.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    suite.addAnonymousImport("hpke-pq", .{ .root_source_file = b.path("testdata/hpke-pq-mlkem768x25519.json") });
    suite.addAnonymousImport("spec-hybrid-key", .{ .root_source_file = b.path("testdata/spec-hybrid-key.txt") });
    suite.addAnonymousImport("age140", .{ .root_source_file = b.path("testdata/age-1.4.0/files.zig") });
    for ([_][2][]const u8{
        .{ "ssh-key", "../zig_ssh/testdata/openssh/ed25519_1" },
        .{ "ssh-key-pw", "../zig_ssh/testdata/openssh/ed25519_1_pw" },
        .{ "ssh-key.pub", "../zig_ssh/testdata/openssh/ed25519_1.pub" },
        .{ "ssh-key-gcm", "../zig_ssh/testdata/keygen/ed25519_gcm" },
        .{ "ssh-key-gcm.pub", "../zig_ssh/testdata/keygen/ed25519_gcm.pub" },
    }) |key| suite.addAnonymousImport(key[0], .{ .root_source_file = b.path(key[1]) });
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const t = b.addTest(.{ .root_module = suite, .filters = filters, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(t).step);
    test_step.dependOn(&streams.step);
    const cli = b.createModule(options(b, "src/cli/zage.zig", target, checked));
    cli.addImport("zig_age", core);
    cli.addOptions("version", version);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli, .filters = filters, .use_llvm = true })).step);
    b.step("test-binary", "Install the tests without running them").dependOn(&b.addInstallArtifact(t, .{ .dest_sub_path = "zig-age-tests" }).step);

    const fuzz = b.createModule(options(b, "tools/fuzz.zig", target, checked));
    fuzz.addImport("zig_age", core);
    fuzz.addAnonymousImport("vectors", .{ .root_source_file = b.path("testdata/vectors.zig") });
    fuzz.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    fuzz.addAnonymousImport("ssh-key", .{ .root_source_file = b.path("../zig_ssh/testdata/openssh/ed25519_1") });
    fuzz.addAnonymousImport("ssh-key-pw", .{ .root_source_file = b.path("../zig_ssh/testdata/openssh/ed25519_1_pw") });
    const fuzz_exe = b.addExecutable(.{ .name = "fuzz-age", .root_module = fuzz, .use_llvm = true });
    b.step("fuzz", "Install the fuzzer").dependOn(&b.addInstallArtifact(fuzz_exe, .{}).step);

    // The core must not need an operating system. Installed, so that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const t_bare = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(options(b, "src/freestanding.zig", t_bare, Optimize.ReleaseSmall));
        imports(b, m, t_bare, Optimize.ReleaseSmall);
        const o = b.addObject(.{ .name = b.fmt("zig_age-{s}", .{@tagName(arch)}), .root_module = m });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);
}

fn options(b: *std.Build, path: []const u8, target: std.Build.ResolvedTarget, optimize: Optimize) std.Build.Module.CreateOptions {
    return .{ .root_source_file = b.path(path), .target = target, .optimize = optimize };
}

/// ML-KEM-768 and the reader of OpenSSH's key files are the forge's own; the rest is std.crypto.
fn imports(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) void {
    m.addImport("ssh_key_file", b.createModule(options(b, "../zig_ssh/src/key_file.zig", target, optimize)));
    m.addImport("ml_kem", b.createModule(options(b, "../zig-quantum-encryption/src/ml_kem_api.zig", target, optimize)));
}
