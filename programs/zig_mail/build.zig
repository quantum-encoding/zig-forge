const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ReleaseSafe keeps every check and does many more random cases in the same time.
    const test_optimize = b.option(Optimize, "test-optimize", "How to build the tests (default ReleaseSafe)") orelse
        if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;

    const share = b.option(u32, "fuzz-share", "Percentage of the random test cases to run (default 100)") orelse 100;
    const settings = b.addOptions();
    settings.addOption(u32, "fuzz_share", share);

    const mod = b.addModule("zig_mail", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

    const tls = b.createModule(.{ .root_source_file = b.path("../zig_tls/src/root.zig"), .target = target, .optimize = optimize });
    const mod_tls = b.addModule("zig_mail_tls", .{ .root_source_file = b.path("src/tls.zig"), .target = target, .optimize = optimize });
    mod_tls.addImport("zig_mail", mod);
    mod_tls.addImport("zig_tls", tls);

    const test_mod = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = test_optimize });
    test_mod.addAnonymousImport("rfc_auth.txt", .{ .root_source_file = b.path("testdata/rfc_auth.txt") });
    const test_step = b.step("test", "Vectors, damaged input and the freestanding check");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "unit", .root_module = test_mod })).step);
    for ([_][]const u8{ "mime_test", "auth_test", "fuzz_test", "auth_fuzz_test", "net_fuzz_test" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = test_optimize, .link_libc = if (std.mem.endsWith(u8, name, "fuzz_test")) true else null });
        m.addImport("zig_mail", test_mod);
        m.addOptions("settings", settings);
        for ([_][]const u8{ "rfc_messages.txt", "rfc_auth.txt" }) |file| m.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = name, .root_module = m })).step);
    }

    const tool = b.createModule(.{ .root_source_file = b.path("tools/zmail.zig"), .target = target, .optimize = optimize });
    tool.addImport("zig_mail", mod);
    tool.addImport("zig_mail_tls", mod_tls);
    tool.addImport("zig_tls", tls);
    b.installArtifact(b.addExecutable(.{ .name = "zmail", .root_module = tool }));

    const net_mod = b.createModule(.{ .root_source_file = b.path("tools/net.zig"), .target = target, .optimize = optimize });
    net_mod.addImport("zig_mail", mod);
    net_mod.addImport("zig_mail_tls", mod_tls);
    net_mod.addImport("zig_tls", tls);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = net_mod })).step);

    // What the comparisons with other implementations drive; not installed by default.
    const compare = b.step("compare-tools", "Build the helpers of tools/compare*.py");
    for ([_][]const u8{ "shape", "suite", "auth", "smtp", "smtpd", "imap" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})), .target = target, .optimize = optimize });
        m.addImport("zig_mail", mod);
        m.addImport("zig_mail_tls", mod_tls);
        m.addImport("zig_tls", tls);
        compare.dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = b.fmt("zig-mail-{s}", .{name}), .root_module = m }), .{}).step);
    }

    const attack_mod = b.createModule(.{ .root_source_file = b.path("tools/attack.zig"), .target = target, .optimize = optimize, .link_libc = true });
    attack_mod.addImport("zig_mail", mod);
    b.step("attack", "Build the attacks of tools/attack.zig").dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "mail-attack", .root_module = attack_mod }), .{}).step);

    // The core must not need an operating system. Installed, so that code is generated too.
    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_mail", b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall }));
        const obj = b.addObject(.{ .name = b.fmt("zig_mail-{s}", .{@tagName(arch)}), .root_module = m });
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/zig_mail-{s}.o", .{@tagName(arch)})).step);
    }
    if (b.option(bool, "test-freestanding", "Compile for freestanding in the test step too (default true)") orelse true) test_step.dependOn(freestanding);
}
