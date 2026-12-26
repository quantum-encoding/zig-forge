const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

const suites = [_][]const u8{ "anchors", "transport", "recordings", "hostile", "fuzz", "files", "login", "server", "sftp" };
const programs = [_][]const u8{ "zssh", "zscp", "zsftp", "zsftp-server" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The protocol, without I/O. `system.zig` is only compiled by programs that use it.
    const mod = library(b, b.addModule("zig_ssh", options(b, "src/root.zig", target, optimize)), target, optimize);

    const test_optimize = b.option(Optimize, "test-optimize", "How to build the tests (default ReleaseSafe)") orelse
        if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    const test_step = b.step("test", "Anchors, loopback, hostile input and freestanding checks");
    const test_lib = library(b, b.createModule(options(b, "src/root.zig", target, test_optimize)), target, test_optimize);
    // Programs of their own, so that they are built and run side by side.
    for (suites) |name| {
        const suite = b.createModule(options(b, b.fmt("src/{s}_test.zig", .{name}), target, test_optimize));
        suite.addImport("zig_ssh", test_lib);
        testdata(b, suite);
        const tests = b.addTest(.{ .name = name, .root_module = suite, .use_llvm = if (test_optimize == Optimize.Debug) null else true });
        const run = &b.addRunArtifact(tests).step;
        test_step.dependOn(run);
        b.step(b.fmt("test-{s}", .{name}), "Only these tests").dependOn(run);
    }

    // The core must not need an operating system.
    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const bare = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const root = b.createModule(options(b, "src/freestanding.zig", bare, Optimize.ReleaseSmall));
        root.addImport("zig_ssh", library(b, b.createModule(options(b, "src/root.zig", bare, Optimize.ReleaseSmall)), bare, Optimize.ReleaseSmall));
        const obj = b.addObject(.{ .name = b.fmt("zig_ssh-{s}-freestanding", .{@tagName(arch)}), .root_module = root });
        // Installed, so that code is generated and not only analysed.
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(freestanding);

    const cli_step = b.step("test-cli", "Only the tests of the programs");
    test_step.dependOn(cli_step);
    for (programs) |name| {
        const root = b.createModule(options(b, b.fmt("src/cli/{s}.zig", .{name}), target, optimize));
        root.addImport("zig_ssh", mod);
        b.installArtifact(b.addExecutable(.{ .name = name, .root_module = root }));
        const checked = b.createModule(options(b, b.fmt("src/cli/{s}.zig", .{name}), target, test_optimize));
        checked.addImport("zig_ssh", test_lib);
        cli_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = name, .root_module = checked, .use_llvm = if (test_optimize == Optimize.Debug) null else true })).step);
    }

    const serve = b.createModule(options(b, "tools/serve.zig", target, optimize));
    serve.addImport("zig_ssh", mod);
    b.step("serve", "Build the server for tools/interop.py").dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "zig-ssh-serve", .root_module = serve }), .{}).step);

    // Long runs of attacks (tools/attack), always with the safety checks.
    const attack = b.step("attack", "Build zig-ssh-attack and zig-ssh-files");
    const safe = library(b, b.createModule(options(b, "src/root.zig", target, Optimize.ReleaseSafe)), target, Optimize.ReleaseSafe);
    for ([_][]const u8{ "attack", "files" }) |name| {
        const root = b.createModule(options(b, b.fmt("tools/attack/{s}.zig", .{name}), target, Optimize.ReleaseSafe));
        root.addImport("zig_ssh", safe);
        attack.dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = b.fmt("zig-ssh-{s}", .{name}), .root_module = root }), .{}).step);
    }

    // Records OpenSSH's side of a connection for the tests (tools/record.sh).
    const record = b.createModule(options(b, "tools/record.zig", target, optimize));
    record.addImport("zig_ssh", mod);
    record.addImport("testing", helpers(b, mod, target, optimize));
    b.step("record", "Build the recorder").dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "zig-ssh-record", .root_module = record }), .{}).step);
}

fn helpers(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const m = b.createModule(options(b, "src/testing.zig", target, optimize));
    m.addImport("zig_ssh", mod);
    return m;
}

fn options(b: *std.Build, path: []const u8, target: std.Build.ResolvedTarget, optimize: Optimize) std.Build.Module.CreateOptions {
    return .{ .root_source_file = b.path(path), .target = target, .optimize = optimize };
}

/// ML-KEM-768 is the forge's own; everything else is std.crypto.
fn library(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    mod.addImport("ml_kem", b.createModule(options(b, "../zig-quantum-encryption/src/ml_kem_api.zig", target, optimize)));
    return mod;
}

fn testdata(b: *std.Build, mod: *std.Build.Module) void {
    for ([_][]const u8{
        "openssh/ed25519_1",                              "openssh/ed25519_1_pw",                                      "openssh/ed25519_1.pub",                              "openssh/ed25519_1.fp",
        "openssh/ed25519_2",                              "openssh/ed25519_2.pub",                                     "openssh/ed25519_2.fp",                               "openssh/known_hosts",
        "keygen/ed25519_gcm",                             "keygen/ed25519_gcm.pub",                                    "recordings/sftp.client",                             "recordings/sftp.server",
        "recordings/host.pub",                            "recordings/server.mlkem768x25519-sha256.chacha20-poly1305", "recordings/server.mlkem768x25519-sha256.aes256-gcm", "recordings/server.curve25519-sha256.chacha20-poly1305",
        "recordings/server.curve25519-sha256.aes256-gcm", "recordings/client.mlkem768x25519-sha256.chacha20-poly1305", "recordings/client.mlkem768x25519-sha256.aes256-gcm", "recordings/client.curve25519-sha256.chacha20-poly1305",
        "recordings/client.curve25519-sha256.aes256-gcm",
    }) |name| mod.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{name})) });
}
