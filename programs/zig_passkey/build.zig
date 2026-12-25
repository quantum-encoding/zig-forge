const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = b.addModule("zig_passkey", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

    // Debug big-number arithmetic is some fifty times slower; ReleaseSafe keeps every check.
    const test_optimize = b.option(Optimize, "test-optimize", "How to build the tests (default ReleaseSafe)") orelse
        if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    const test_core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = test_optimize });
    const test_step = b.step("test", "Vectors, negatives and the freestanding check");
    const tests = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = test_optimize });
    tests.addImport("zig_passkey", test_core);
    const files = [_][]const u8{ "rfc8949-appendix-a.txt", "rfc8949-appendix-f.txt", "webauthn-level3-section-16.txt", "signatures.txt", "chains.txt", "pin.txt", "canokey-session-1.txt", "canokey-session-2.txt" };
    for (files) |file| tests.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "tests", .root_module = tests, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null })).step);

    // zig build fuzz, then zig-out/bin/fuzz SECONDS SEED
    const fuzz = b.createModule(.{ .root_source_file = b.path("src/fuzz.zig"), .target = target, .optimize = test_optimize, .link_libc = true });
    fuzz.addImport("zig_passkey", test_core);
    for (files) |file| fuzz.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
    const fuzzer = b.addExecutable(.{ .name = "fuzz", .root_module = fuzz, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    b.step("fuzz", "Install the fuzzer").dependOn(&b.addInstallArtifact(fuzzer, .{}).step);

    // zig build record, for Linux: the session of src/session.zig with a software authenticator.
    if (target.result.os.tag == .linux) {
        const record = b.createModule(.{ .root_source_file = b.path("src/record.zig"), .target = target, .optimize = test_optimize });
        record.addImport("zig_passkey", test_core);
        b.step("record", "Install the recorder").dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "record", .root_module = record }), .{}).step);
    }

    // The core must not need an operating system. Installed, so that code is generated too.
    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const bare = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = bare, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_passkey", b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = bare, .optimize = Optimize.ReleaseSmall }));
        const obj = b.addObject(.{ .name = b.fmt("zig_passkey-{s}", .{@tagName(arch)}), .root_module = m });
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/zig_passkey-{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(freestanding);

    // The command line tool. zig_tls reads PEM files for it; the library does without.
    const tool = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    tool.addImport("zig_passkey", b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize }));
    tool.addImport("zig_tls", b.createModule(.{ .root_source_file = b.path("../zig_tls/src/root.zig"), .target = target, .optimize = optimize }));
    b.installArtifact(b.addExecutable(.{ .name = "zpasskey", .root_module = tool }));
}
